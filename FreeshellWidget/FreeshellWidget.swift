//
//  FreeshellWidget.swift
//  FreeshellWidget
//
//  Freeshell 桌面 / 锁屏小组件（信息面板风格）。
//
//  设计要点（参考 Scripting 信息面板的数据层与渲染分离思路）：
//  - 数据层：主 App 把 WidgetSnapshot 写入证书已授权的 App Group 容器
//    （FreeshellKit.WidgetSnapshotStore，组 ID 运行时自动适配不写死，
//    连接成功即写基础快照、连接期间低频采样补指标），扩展只读快照，绝不在扩展里
//    发起 SSH 连接。扩展的内存 / 时间预算不适合做网络采样，凭据也不
//    应该进入扩展进程。
//  - 渲染层：按 WidgetFamily 分尺寸渲染；所有尺寸都显示更新时间，
//    快照超过 staleThreshold（30 分钟）时明确标注“数据已过期”，
//    不把旧数据伪装成实时数据。
//  - 刷新策略：Timeline 以 .after(约 15 分钟) 为量级。WidgetKit 有
//    每日刷新预算，小组件不是实时监控；主 App 每次采样完成后应调用
//    WidgetCenter.shared.reloadTimelines(ofKind:) 主动刷新本组件
//    （kind 见 ServerStatusWidget.kind），那才是数据变新的主要路径。
//  - 配置方式：首版用 StaticConfiguration，展示主 App 写入快照的
//    收藏 / 最近主机（顺序由主 App 决定，扩展不重排）。
//    iOS 14 的 IntentConfiguration 需要 .intentdefinition + 生成的
//    Intent 类型，复杂度高且收益低；后续若要“每组件选一台主机”，
//    可在 iOS 16+ 用 AppIntentConfiguration（App Intents）实现，
//    或补 IntentDefinition 走 IntentConfiguration，届时只换
//    configuration 构造与 Provider 的参数读取，渲染层不用动。
//  - iOS 17 交互按钮（项11）：重连 / 执行片段用 Button(intent:)，
//    意图只把动作写进 App Group 待办（SharedPendingActionStore）
//    并打开主 App 执行，扩展不长连 SSH、不持有凭据，也不做
//    “假刷新”采样。iOS 14–16 退化为深链（重连进主机页；片段
//    深链 freeshell://run/<uuid>?command=… 待主 App 解析命令，
//    接入前只连接不执行）。Live Activity 同理：iOS 17+ 显示
//    重连/断开按钮（LiveActivityIntent 写待办 + 打开 App），
//    低版本只显示状态。片段内容取 App Group 中主 App 写入的
//    用户片段，未写时用默认只读片段 df -h。
//  - 多语言：全部文案走本地化字符串（zh-Hans / zh-Hant / en，默认
//    跟随系统）；代码里不硬编码中文字符串，注释除外。主 App 内的
//    手动语言选择经 App Group 共享（SharedSettings），小组件跟随
//    该选择读取对应 .lproj，未设置时跟随系统（繁体系统匹配 zh-Hant）。
//  - 兼容：最低 iOS 14。锁屏 accessory 家族 iOS 16 门控，
//    containerBackground iOS 17 门控；禁用 NavigationStack、
//    foregroundStyle 等高版本 API（门控的除外）。
//  - 液态玻璃：iOS 26+（编译器 6.2+）面板与按钮用 glassEffect，
//    随系统透明/着色模式自适应，关键元素 widgetAccentable 标记；
//    旧系统回退毛玻璃（iOS 15+ ultraThinMaterial，iOS 14 渐变），
//    锁屏 accessory 始终透明让系统材质生效。
//

import WidgetKit
import SwiftUI
#if canImport(AppIntents)
import AppIntents
#endif
#if canImport(ActivityKit)
import ActivityKit
#endif
import FreeshellKit

// MARK: - 本地化

/// 统一取词入口。key 必须同时存在于 zh-Hans / zh-Hant / en 的
/// Localizable.strings 中。
private func L(_ key: String) -> String {
    // 跟随主 App 内语言选择（App Group 共享），未设置时跟随系统。
    let code = SharedSettings.effectiveLanguageCode
    if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
       let bundle = Bundle(path: path) {
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }
    return NSLocalizedString(key, comment: "")
}

/// 带占位符的取词（格式串来自 Localizable.strings）。
private func Lf(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), arguments: args)
}

// MARK: - 数据层（只读快照）

/// 快照读取的唯一适配点。
/// 契约：FreeshellKit.WidgetSnapshotStore 负责 App Group 容器读写
/// （不可用时降级 Documents）。若 Kit 侧最终签名与此处不同，
/// 只需改这一行，渲染层不受影响。
private enum SnapshotLoader {
    static func load() -> WidgetSnapshot? {
        WidgetSnapshotStore().load()
    }
}

/// Timeline 条目：一个时间点 + 当时读到的快照（可能为 nil）。
struct FreeshellEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    /// 是否为占位 / 预览用的示例数据（不代表真实采样）。
    let isSample: Bool

    init(date: Date, snapshot: WidgetSnapshot?, isSample: Bool = false) {
        self.date = date
        self.snapshot = snapshot
        self.isSample = isSample
    }

    var hosts: [WidgetHostSnapshot] {
        snapshot?.hosts ?? []
    }

    var firstHost: WidgetHostSnapshot? {
        hosts.first
    }

    var onlineCount: Int {
        // 按每台主机自己的 updatedAt 判新鲜度：generatedAt 被其他
        // 主机刷新时，旧主机的 online 不能永久冒充在线。
        hosts.filter { $0.effectiveOnline(now: date) }.count
    }

    /// 快照是否已过期：无快照不算“过期”（走空状态），
    /// 有快照但生成时间超过阈值才标注过期。
    var isStale: Bool {
        guard let generatedAt = snapshot?.generatedAt else { return false }
        return date.timeIntervalSince(generatedAt) > FreeshellWidgetConstants.staleThreshold
    }
}

private enum FreeshellWidgetConstants {
    /// 超过 30 分钟未更新即标注过期。
    static let staleThreshold: TimeInterval = 30 * 60
    /// Timeline 刷新间隔量级：15 分钟（WidgetKit 预算内，且不假装实时）。
    static let refreshInterval: TimeInterval = 15 * 60
}

struct FreeshellTimelineProvider: TimelineProvider {
    typealias Entry = FreeshellEntry

    /// 加载占位：用示例数据撑起版式（系统会打码处理）。
    func placeholder(in context: Context) -> FreeshellEntry {
        FreeshellEntry(date: Date(), snapshot: SampleData.snapshot, isSample: true)
    }

    /// 小组件画廊预览用示例数据；真实快照（哪怕为空）照实展示，
    /// 让用户在添加前就知道当前有没有数据。
    func getSnapshot(in context: Context, completion: @escaping (FreeshellEntry) -> Void) {
        if context.isPreview {
            completion(FreeshellEntry(date: Date(), snapshot: SampleData.snapshot, isSample: true))
        } else {
            completion(FreeshellEntry(date: Date(), snapshot: SnapshotLoader.load()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FreeshellEntry>) -> Void) {
        let now = Date()
        let snapshot = SnapshotLoader.load()
        var entries = [FreeshellEntry(date: now, snapshot: snapshot)]
        // 预生成一条“过期翻转”条目：最早一台在线主机新鲜度到期时
        // 自动显示离线/过期，不编造未来指标，只改状态判定时间。
        if let snapshot {
            let expiries = snapshot.hosts.filter { $0.online }
                .map { $0.updatedAt.addingTimeInterval(
                    WidgetFreshness.onlineStaleAfter + 1) }
                .filter { $0 > now }
            if let flip = expiries.min() {
                entries.append(FreeshellEntry(date: flip, snapshot: snapshot))
            }
        }
        let nextRefresh = now.addingTimeInterval(FreeshellWidgetConstants.refreshInterval)
        completion(Timeline(entries: entries, policy: .after(nextRefresh)))
    }
}

/// 预览 / 占位示例数据。主机名使用 example.com 保留域名，
/// 不含任何真实地址。
private enum SampleData {
    static var snapshot: WidgetSnapshot {
        let now = Date()
        return WidgetSnapshot(
            generatedAt: now.addingTimeInterval(-4 * 60),
            hosts: [
                WidgetHostSnapshot(
                    id: UUID(uuidString: "00000000-0000-4000-8000-000000000001") ?? UUID(),
                    name: L("widget.sample.host1"),
                    hostname: "web.example.com",
                    online: true,
                    cpuPercent: 42,
                    memoryPercent: 63,
                    diskPercent: 71,
                    load1: 1.24,
                    uptimeSeconds: 12 * 24 * 3600 + 5 * 3600,
                    netRxRate: 1_240_000,
                    netTxRate: 386_000,
                    updatedAt: now.addingTimeInterval(-4 * 60)
                ),
                WidgetHostSnapshot(
                    id: UUID(uuidString: "00000000-0000-4000-8000-000000000002") ?? UUID(),
                    name: L("widget.sample.host2"),
                    hostname: "db.example.com",
                    online: true,
                    cpuPercent: 78,
                    memoryPercent: 84,
                    diskPercent: 55,
                    load1: 3.08,
                    uptimeSeconds: 3 * 24 * 3600 + 9 * 3600,
                    netRxRate: 512_000,
                    netTxRate: 2_100_000,
                    updatedAt: now.addingTimeInterval(-6 * 60)
                ),
                WidgetHostSnapshot(
                    id: UUID(uuidString: "00000000-0000-4000-8000-000000000003") ?? UUID(),
                    name: L("widget.sample.host3"),
                    hostname: "backup.example.com",
                    online: false,
                    cpuPercent: nil,
                    memoryPercent: nil,
                    diskPercent: nil,
                    load1: nil,
                    uptimeSeconds: nil,
                    netRxRate: nil,
                    netTxRate: nil,
                    updatedAt: now.addingTimeInterval(-52 * 60)
                )
            ]
        )
    }
}

// MARK: - 格式化

private enum Fmt {
    /// 百分比：42% ；无数据为占位符。
    static func percent(_ value: Double?) -> String {
        guard let value = value else { return L("widget.unknown") }
        return "\(Int(value.rounded()))%"
    }

    /// 速率（字节/秒）→ 人类可读，如 1.2 MB/s。
    static func rate(_ bytesPerSecond: Double?) -> String {
        guard let value = bytesPerSecond else { return L("widget.unknown") }
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var scaled = max(value, 0)
        var unitIndex = 0
        while scaled >= 1024, unitIndex < units.count - 1 {
            scaled /= 1024
            unitIndex += 1
        }
        if unitIndex == 0 {
            return "\(Int(scaled.rounded())) \(units[unitIndex])"
        }
        return String(format: "%.1f %@", scaled, units[unitIndex])
    }

    /// 负载（1 分钟均值），保留两位小数。
    static func load(_ value: Double?) -> String {
        guard let value = value else { return L("widget.unknown") }
        return String(format: "%.2f", value)
    }

    /// 运行时长：12天 5小时 / 9小时 20分 / 45分。
    static func uptime(_ seconds: Double?) -> String {
        guard let seconds = seconds, seconds >= 0 else { return L("widget.unknown") }
        let totalMinutes = Int(seconds) / 60
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return Lf("widget.uptime.days_hours", days, hours)
        }
        if hours > 0 {
            return Lf("widget.uptime.hours_minutes", hours, minutes)
        }
        return Lf("widget.uptime.minutes", minutes)
    }

    /// 相对时间（跟随系统语言与区域），如“4分钟前” / "4 min. ago"。
    static func relativeTime(_ date: Date, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale.current
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// 指标配色：正常绿、偏高橙、过高红；离线 / 无数据灰。
    static func metricColor(_ value: Double?, warn: Double = 70, critical: Double = 90) -> Color {
        guard let value = value else { return Color.secondary }
        if value >= critical { return Color.red }
        if value >= warn { return Color.orange }
        return Color.green
    }

    /// 进度条填充比例，钳制在 0...1。
    static func fraction(_ value: Double?) -> CGFloat {
        guard let value = value else { return 0 }
        return CGFloat(min(max(value, 0), 100) / 100)
    }
}

/// 深链：点按打开主 App 对应主机。无主机时只打开主 App。
private func deepLink(for host: WidgetHostSnapshot?) -> URL? {
    if let host = host {
        return URL(string: "freeshell://host/\(host.id.uuidString)")
    }
    return URL(string: "freeshell://")
}

/// 片段深链（iOS 14–16 退化路径）：主 App 现有深链处理会连接
/// 该主机；command 参数待主 App 解析后发送（父级整合点）。
private func snippetDeepLink(for host: WidgetHostSnapshot,
                             command: String) -> URL? {
    var components = URLComponents()
    components.scheme = "freeshell"
    components.host = "run"
    components.path = "/\(host.id.uuidString)"
    components.queryItems = [URLQueryItem(name: "command", value: command)]
    return components.url
}

// MARK: - 交互按钮（iOS 17+ Button(intent:)，低版本深链）

/// 重连 + 执行片段按钮组。意图定义在 Shared/LiveActivityAttributes.swift
/// （主 App 与扩展共用同一份源码）；只写 App Group 待办并打开主 App，
/// App Group 失效时待办静默丢弃、仍打开 App，不崩溃。
private struct HostActionButtons: View {
    let host: WidgetHostSnapshot

    private var snippet: (name: String?, command: String) {
        SharedPendingActionStore.widgetSnippet()
    }

    private var snippetLabel: String {
        snippet.name ?? L("widget.action.snippet.default")
    }

    @ViewBuilder
    var body: some View {
        #if compiler(>=5.9) && canImport(AppIntents)
        if #available(iOSApplicationExtension 17.0, *) {
            HStack(spacing: 8) {
                Button(intent: WidgetReconnectIntent(
                    hostID: host.id.uuidString)) {
                    actionLabel(L("widget.action.reconnect"),
                                systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                Button(intent: WidgetRunSnippetIntent(
                    hostID: host.id.uuidString, command: snippet.command)) {
                    actionLabel(snippetLabel, systemImage: "terminal")
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
        } else {
            deepLinkButtons
        }
        #else
        deepLinkButtons
        #endif
    }

    private var deepLinkButtons: some View {
        HStack(spacing: 8) {
            if let url = deepLink(for: host) {
                Link(destination: url) {
                    actionLabel(L("widget.action.reconnect"),
                                systemImage: "arrow.clockwise")
                }
            }
            if let url = snippetDeepLink(for: host, command: snippet.command) {
                Link(destination: url) {
                    actionLabel(snippetLabel, systemImage: "terminal")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func actionLabel(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .glassCapsuleBackground()
    }
}

/// Live Activity 按钮组：iOS 17+ 才显示（LiveActivityIntent），
/// 低版本只显示状态（不放深链按钮，避免误触断开预期落空）。
private struct LiveActivityActionButtons: View {
    let hostID: String
    let connected: Bool

    @ViewBuilder
    var body: some View {
        #if compiler(>=5.9) && canImport(AppIntents)
        if #available(iOSApplicationExtension 17.0, *) {
            HStack(spacing: 8) {
                Button(intent: LiveActivityReconnectIntent(hostID: hostID)) {
                    label(L("widget.action.reconnect"),
                          systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                if connected {
                    Button(intent: LiveActivityDisconnectIntent(hostID: hostID)) {
                        label(L("widget.action.disconnect"),
                              systemImage: "xmark.circle")
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
        } else {
            EmptyView()
        }
        #else
        EmptyView()
        #endif
    }

    private func label(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .glassCapsuleBackground()
    }
}

// MARK: - 通用小部件视图

/// 在线状态点：绿 = 在线，红 = 离线。
private struct StatusDot: View {
    let online: Bool
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(online ? Color.green : Color.red)
            .frame(width: size, height: size)
            .widgetAccentableIfAvailable()
    }
}

/// 一行指标：标签 + 进度条 + 数值。
private struct MetricBar: View {
    let label: String
    let value: Double?
    var warn: Double = 70
    var critical: Double = 90
    var labelWidth: CGFloat = 30

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: labelWidth, alignment: .leading)
                .lineLimit(1)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.22))
                    Capsule()
                        .fill(Fmt.metricColor(value, warn: warn, critical: critical))
                        .frame(width: max(geometry.size.width * Fmt.fraction(value), value == nil ? 0 : 4))
                }
            }
            .frame(height: 6)
            Text(Fmt.percent(value))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                
                .frame(width: 36, alignment: .trailing)
        }
    }
}

/// 环形指标（锁屏圆形 / 大尺寸点缀用）。
private struct MetricRing: View {
    let value: Double?
    var lineWidth: CGFloat = 7

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: Fmt.fraction(value))
                .stroke(
                    Fmt.metricColor(value),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
        }
    }
}

/// 更新时间 + 过期标注。所有尺寸共用，保证口径一致：
/// 只要有快照就显示“更新于 X 前”，过期再加醒目标注。
private struct UpdatedFooter: View {
    let entry: FreeshellEntry
    var compact: Bool = false

    var body: some View {
        if let generatedAt = entry.snapshot?.generatedAt {
            HStack(spacing: 4) {
                Text(Lf("widget.updated_at", Fmt.relativeTime(generatedAt, now: entry.date)))
                    .font(.system(size: compact ? 9 : 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if entry.isStale {
                    Text(L("widget.stale"))
                        .font(.system(size: compact ? 9 : 10, weight: .bold))
                        .foregroundColor(.orange)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

/// 无快照 / 无主机时的降级占位：给出可执行指引而不是一片空白——
/// 打开 App 连接主机自动同步；仍无数据多半是证书未授权 App Group，
/// 需关 lcsign「移除 embedded」重签并删旧小组件重新添加。
/// 中/大尺寸完整三步，小尺寸精简为一段（关键步骤不截断）。
private struct EmptyStateView: View {
    let hasSnapshot: Bool
    var isCompact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 4 : 6) {
            HStack(spacing: 6) {
                StatusDot(online: false)
                Text(L("widget.title"))
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)
            }
            Text(L(hasSnapshot ? "widget.empty.no_hosts_title" : "widget.empty.no_snapshot_title"))
                .font(.system(size: 12, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if isCompact {
                Text(L("widget.empty.compact"))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .minimumScaleFactor(0.85)
            } else {
                Text(L(hasSnapshot ? "widget.empty.no_hosts_message" : "widget.empty.no_snapshot_message"))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                stepText("widget.empty.step.open")
                stepText("widget.empty.step.resign")
                stepText("widget.empty.step.readd")
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func stepText(_ key: String) -> some View {
        Text(L(key))
            .font(.system(size: 11))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 面板背景回退（iOS 26 以下）：毛玻璃 + 系统背景色渐变，
/// 深浅色自动适配；iOS 14 无 Material 时只有渐变，不回归。
private struct PanelBackground: View {
    @ViewBuilder
    var body: some View {
        ZStack {
            if #available(iOS 15.0, *) {
                Rectangle().fill(.ultraThinMaterial)
            }
            LinearGradient(
                gradient: Gradient(colors: [
                    Color(UIColor.systemBackground).opacity(0.72),
                    Color(UIColor.secondarySystemBackground).opacity(0.72)
                ]),
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

extension View {
    /// iOS 17+ 必须走 containerBackground，否则系统会给默认背景并
    /// 可能裁切内容；低版本用普通 background。
    /// 锁屏 accessory 家族保持透明，让系统 vibrant 材质生效。
    @ViewBuilder
    func widgetPanelBackground(isAccessory: Bool) -> some View {
        if isAccessory {
            // 锁屏始终透明：系统 vibrant/玻璃材质与着色模式自行生效。
            if #available(iOS 17.0, *) {
                self.containerBackground(Color.clear, for: .widget)
            } else {
                self
            }
        } else {
            #if compiler(>=6.2)
            if #available(iOSApplicationExtension 26.0, *) {
                // 液态玻璃容器：随系统透明（Clear）与着色（Tinted）
                // 模式自适应，不再压不透明渐变。
                self.containerBackground(for: .widget) {
                    Color.clear.glassEffect(.regular, in: Rectangle())
                }
            } else if #available(iOS 17.0, *) {
                self.containerBackground(for: .widget) {
                    PanelBackground()
                }
            } else {
                self.background(PanelBackground())
            }
            #else
            if #available(iOS 17.0, *) {
                self.containerBackground(for: .widget) {
                    PanelBackground()
                }
            } else {
                self.background(PanelBackground())
            }
            #endif
        }
    }

    /// 胶囊按钮背景：iOS 26+ 液态玻璃，旧系统半透明胶囊回退。
    @ViewBuilder
    func glassCapsuleBackground() -> some View {
        #if compiler(>=6.2)
        if #available(iOSApplicationExtension 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(Color.secondary.opacity(0.16))
                .clipShape(Capsule())
        }
        #else
        self.background(Color.secondary.opacity(0.16))
            .clipShape(Capsule())
        #endif
    }

    /// 着色/透明模式下进入强调组（iOS 16+ widgetAccentable，旧 SDK 编译期排除）。
    @ViewBuilder
    func widgetAccentableIfAvailable() -> some View {
        #if compiler(>=5.7)
        if #available(iOSApplicationExtension 16.0, *) {
            self.widgetAccentable()
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// 内容边距：iOS 17 系统已加默认边距，这里只补一点；
/// iOS 14–16 没有默认边距，需要自己给足。
private func panelPadding(isAccessory: Bool) -> CGFloat {
    if isAccessory { return 2 }
    if #available(iOS 17.0, *) { return 2 }
    return 12
}

// MARK: - 小尺寸（单主机重点指标）

private struct SmallView: View {
    let entry: FreeshellEntry
    let host: WidgetHostSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                StatusDot(online: host.effectiveOnline(now: entry.date))
                Text(host.name)
                    .font(.system(size: 14, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Text(L(host.effectiveOnline(now: entry.date) ? "widget.online" : (host.online ? "widget.stale" : "widget.offline")))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(host.effectiveOnline(now: entry.date) ? .green : .red)
            }
            Text(host.hostname)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            VStack(spacing: 4) {
                MetricBar(label: L("widget.cpu_short"), value: host.cpuPercent)
                MetricBar(label: L("widget.memory_short"), value: host.memoryPercent)
                MetricBar(label: L("widget.disk_short"), value: host.diskPercent, warn: 80, critical: 92)
            }

            // 小尺寸空间有限：操作按钮行替代网络速率行
            // （速率在中/大尺寸仍显示）。
            HostActionButtons(host: host)

            HStack(spacing: 8) {
                Text(Lf("widget.load_value", Fmt.load(host.load1)))
                    .lineLimit(1)
                Text(Lf("widget.uptime_value", Fmt.uptime(host.uptimeSeconds)))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.system(size: 10))
            .foregroundColor(.secondary)

            Spacer(minLength: 0)
            UpdatedFooter(entry: entry, compact: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - 中 / 大尺寸（多主机列表）

/// 列表行：主机名 + 状态 + 关键数值 + 三条进度条。
/// detailed = true（大尺寸）时多一行网络 / 负载 / 运行时长。
private struct HostRow: View {
    let host: WidgetHostSnapshot
    let now: Date
    var detailed: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: detailed ? 4 : 3) {
            HStack(spacing: 5) {
                StatusDot(online: host.effectiveOnline(now: now), size: 7)
                Text(host.name)
                    .font(.system(size: detailed ? 13 : 12, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(host.hostname)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if host.effectiveOnline(now: now) {
                    Text("↓ \(Fmt.rate(host.netRxRate))  ↑ \(Fmt.rate(host.netTxRate))")
                        .font(.system(size: 10, design: .rounded))
                        
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    Text(L(host.online ? "widget.stale" : "widget.offline"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.red)
                }
            }

            HStack(spacing: 10) {
                MetricBar(label: L("widget.cpu_short"), value: host.cpuPercent, labelWidth: 26)
                MetricBar(label: L("widget.memory_short"), value: host.memoryPercent, labelWidth: 26)
                MetricBar(label: L("widget.disk_short"), value: host.diskPercent, warn: 80, critical: 92, labelWidth: 26)
            }

            if detailed {
                HStack(spacing: 10) {
                    Text(Lf("widget.load_value", Fmt.load(host.load1)))
                    Text(Lf("widget.uptime_value", Fmt.uptime(host.uptimeSeconds)))
                    Spacer(minLength: 0)
                    // 单台主机的采样时间可能比快照生成时间更旧，单独标注。
                    Text(Lf("widget.host_updated_at", Fmt.relativeTime(host.updatedAt, now: now)))
                        .truncationMode(.tail)
                }
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)
            }
        }
        .opacity(host.effectiveOnline(now: now) ? 1 : 0.55)
    }
}

private struct HostListView: View {
    let entry: FreeshellEntry
    /// 中尺寸 3 台、大尺寸 5 台（详细行更高，塞更多会挤爆版式）。
    let maxHosts: Int
    var detailed: Bool = false

    var body: some View {
        // 中尺寸加操作按钮行后只放 2 台，避免挤爆版式；
        // 大尺寸详细行仍放满 maxHosts 台。
        let effectiveMax = detailed ? maxHosts : max(1, maxHosts - 1)
        let visibleHosts = Array(entry.hosts.prefix(effectiveMax))
        let hiddenCount = entry.hosts.count - visibleHosts.count

        VStack(alignment: .leading, spacing: detailed ? 8 : 6) {
            HStack(spacing: 6) {
                Text(L("widget.title"))
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Lf("widget.hosts_online", entry.onlineCount, entry.hosts.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(entry.onlineCount == entry.hosts.count ? .green : .orange)
                    .lineLimit(1)
            }

            if let first = entry.firstHost {
                HostActionButtons(host: first)
            }

            ForEach(visibleHosts) { host in
                // 中 / 大尺寸每行独立深链到对应主机；
                // 整块 widgetURL 作为空白区域的兜底（指向第一台）。
                if let url = deepLink(for: host) {
                    Link(destination: url) {
                        HostRow(host: host, now: entry.date, detailed: detailed)
                    }
                    .foregroundColor(.primary)
                } else {
                    HostRow(host: host, now: entry.date, detailed: detailed)
                }
                if host.id != visibleHosts.last?.id {
                    Divider()
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                UpdatedFooter(entry: entry)
                if hiddenCount > 0 {
                    Text(Lf("widget.more_hosts", hiddenCount))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - 锁屏 accessory（iOS 16+ 家族，渲染本身不依赖高版本 API）

private struct AccessoryCircularView: View {
    let entry: FreeshellEntry

    var body: some View {
        if let host = entry.firstHost {
            ZStack {
                MetricRing(value: host.effectiveOnline(now: entry.date) ? host.cpuPercent : nil, lineWidth: 6)
                VStack(spacing: 0) {
                    Text(host.effectiveOnline(now: entry.date) ? Fmt.percent(host.cpuPercent) : L("widget.unknown"))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(L("widget.cpu_short"))
                        .font(.system(size: 8, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .padding(4)
            }
        } else {
            ZStack {
                MetricRing(value: nil, lineWidth: 6)
                Text(L("widget.unknown"))
                    .font(.system(size: 13, weight: .bold))
            }
        }
    }
}

private struct AccessoryRectangularView: View {
    let entry: FreeshellEntry

    var body: some View {
        if let host = entry.firstHost {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    StatusDot(online: host.effectiveOnline(now: entry.date), size: 7)
                    Text(host.name)
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    Text(Lf("widget.hosts_online", entry.onlineCount, entry.hosts.count))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Text(Lf(
                    "widget.accessory.metrics",
                    Fmt.percent(host.cpuPercent),
                    Fmt.percent(host.memoryPercent),
                    Fmt.percent(host.diskPercent)
                ))
                .font(.system(size: 11, design: .rounded))
                
                .lineLimit(1)
                UpdatedFooter(entry: entry, compact: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("widget.title"))
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)
                Text(L("widget.empty.accessory"))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct AccessoryInlineView: View {
    let entry: FreeshellEntry

    var body: some View {
        if let host = entry.firstHost {
            // 单行文本：状态点 + 主机名 + CPU；过期时追加标注。
            if entry.isStale {
                Text(Lf("widget.accessory.inline_stale", host.name, Fmt.percent(host.cpuPercent)))
            } else {
                Text(Lf("widget.accessory.inline", host.name, Fmt.percent(host.cpuPercent)))
            }
        } else {
            Text(L("widget.empty.inline"))
        }
    }
}

// MARK: - 入口视图（按 family 分发）

struct FreeshellWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: FreeshellEntry

    private var isAccessory: Bool {
        if #available(iOS 16.0, *) {
            return family == .accessoryCircular
                || family == .accessoryRectangular
                || family == .accessoryInline
        }
        return false
    }

    private var isInline: Bool {
        if #available(iOS 16.0, *) {
            return family == .accessoryInline
        }
        return false
    }

    @ViewBuilder
    var body: some View {
        if isInline {
            // accessoryInline 只接受文本型根视图，不能套 padding /
            // frame / 背景，否则系统无法提取单行文本渲染。
            AccessoryInlineView(entry: entry)
                .widgetURL(deepLink(for: entry.firstHost))
        } else {
            content
                .padding(panelPadding(isAccessory: isAccessory))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .widgetPanelBackground(isAccessory: isAccessory)
                // 小尺寸 / 锁屏整块点按进对应主机；中 / 大尺寸行内 Link
                // 优先，空白处落到这里（第一台主机）。
                .widgetURL(deepLink(for: entry.firstHost))
        }
    }

    @ViewBuilder
    private var content: some View {
        if #available(iOS 16.0, *) {
            if family == .accessoryCircular {
                AccessoryCircularView(entry: entry)
            } else if family == .accessoryRectangular {
                AccessoryRectangularView(entry: entry)
            } else if family == .accessoryInline {
                AccessoryInlineView(entry: entry)
            } else {
                systemContent
            }
        } else {
            systemContent
        }
    }

    @ViewBuilder
    private var systemContent: some View {
        if entry.hosts.isEmpty {
            EmptyStateView(hasSnapshot: entry.snapshot != nil,
                           isCompact: family == .systemSmall)
        } else if family == .systemSmall {
            // hosts 非空已由上一分支保证，firstHost 必有值；
            // 仍用 if let 兜底，避免强制解包。
            if let host = entry.firstHost {
                SmallView(entry: entry, host: host)
            } else {
                EmptyStateView(hasSnapshot: entry.snapshot != nil,
                               isCompact: family == .systemSmall)
            }
        } else if family == .systemLarge {
            HostListView(entry: entry, maxHosts: 5, detailed: true)
        } else {
            // systemMedium 及其余未知尺寸按中尺寸渲染。
            HostListView(entry: entry, maxHosts: 3, detailed: false)
        }
    }
}

// MARK: - Widget 定义

struct ServerStatusWidget: Widget {
    /// 主 App 采样后以此 kind 调用 reloadTimelines 主动刷新。
    static let kind = "com.sngxpro3.freeshell.widget.server-status"

    /// 锁屏 accessory 家族 iOS 16 才存在，条件构造；
    /// iOS 14 / 15 只声明主屏幕三种尺寸。
    private var supportedFamilies: [WidgetFamily] {
        if #available(iOS 16.0, *) {
            return [
                .systemSmall,
                .systemMedium,
                .systemLarge,
                .accessoryCircular,
                .accessoryRectangular,
                .accessoryInline
            ]
        }
        return [.systemSmall, .systemMedium, .systemLarge]
    }

    var body: some WidgetConfiguration {
        // StaticConfiguration：首版不做每组件配置，展示收藏 / 最近主机。
        // 后续可加配置的路径见文件头注释。
        StaticConfiguration(kind: ServerStatusWidget.kind, provider: FreeshellTimelineProvider()) { entry in
            FreeshellWidgetEntryView(entry: entry)
        }
        .configurationDisplayName(Text(L("widget.display_name")))
        .description(Text(L("widget.description")))
        .supportedFamilies(supportedFamilies)
    }
}

// MARK: - Live Activity（iOS 16.1+，与桌面小组件共用同一 appex）

#if canImport(ActivityKit)
/// 会话状态 Live Activity：锁屏横幅 + 灵动岛。状态文案由主 App 本地化后传入，
/// 扩展不发起 SSH、不持有凭据；低版本系统不注册此组件，桌面小组件照常。
@available(iOSApplicationExtension 16.1, *)
struct SessionLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SessionActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(context.state.connected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.hostName)
                        .font(.headline).lineLimit(1)
                    Text(context.state.statusText)
                        .font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer()
                if let ms = context.state.latencyMs {
                    Text("\(ms) ms")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
            LiveActivityActionButtons(hostID: context.attributes.hostID,
                                      connected: context.state.connected)
            }
            .padding(14)
            .widgetURL(URL(string: "freeshell://host/\(context.attributes.hostID)"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(context.state.connected ? Color.green : Color.orange)
                            .frame(width: 9, height: 9)
                        Text(context.attributes.hostName).lineLimit(1)
                    }
                    .font(.caption)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let ms = context.state.latencyMs {
                        Text("\(ms) ms")
                            .font(.system(.caption, design: .monospaced))
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(context.state.statusText)
                            .font(.caption).foregroundColor(.secondary).lineLimit(1)
                        LiveActivityActionButtons(
                            hostID: context.attributes.hostID,
                            connected: context.state.connected)
                    }
                }
            } compactLeading: {
                Circle()
                    .fill(context.state.connected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
            } compactTrailing: {
                if let ms = context.state.latencyMs {
                    Text("\(ms)")
                        .font(.system(.caption2, design: .monospaced))
                } else {
                    Image(systemName: "terminal").font(.caption2)
                }
            } minimal: {
                Circle()
                    .fill(context.state.connected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
            }
            .widgetURL(URL(string: "freeshell://host/\(context.attributes.hostID)"))
        }
    }
}
#endif

// MARK: - 控制中心组件（iOS 18+）：一键连接第一台主机

#if canImport(AppIntents)
import AppIntents

@available(iOSApplicationExtension 16.0, *)
struct ConnectFirstHostIntent: AppIntent {
    static var title: LocalizedStringResource = "widget.control.connect"
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        if let first = WidgetSnapshotStore().load()?.hosts.first {
            SharedSettings.setPendingAction(hostID: first.id.uuidString,
                                            command: nil)
        }
        return .result()
    }
}

@available(iOSApplicationExtension 18.0, *)
struct ConnectControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(
            kind: "com.sngxpro3.freeshell.widget.control-connect") {
            ControlWidgetButton(action: ConnectFirstHostIntent()) {
                Label(L("widget.control.connect"), systemImage: "terminal")
            }
        }
        .displayName(LocalizedStringResource(stringLiteral: L("widget.control.connect")))
        .description(LocalizedStringResource(stringLiteral: L("widget.control.description")))
    }
}
#endif

@main
struct FreeshellWidgetBundle: WidgetBundle {
    var body: some Widget {
        ServerStatusWidget()
        #if canImport(ActivityKit)
        if #available(iOSApplicationExtension 16.1, *) {
            SessionLiveActivityWidget()
        }
        #endif
        #if canImport(AppIntents)
        if #available(iOSApplicationExtension 18.0, *) {
            ConnectControlWidget()
        }
        #endif
    }
}

// MARK: - 预览

struct FreeshellWidget_Previews: PreviewProvider {
    static var previews: some View {
        let entry = FreeshellEntry(date: Date(), snapshot: SampleData.snapshot, isSample: true)
        Group {
            FreeshellWidgetEntryView(entry: entry)
                .previewContext(WidgetPreviewContext(family: .systemSmall))
                .previewDisplayName("systemSmall")
            FreeshellWidgetEntryView(entry: entry)
                .previewContext(WidgetPreviewContext(family: .systemMedium))
                .previewDisplayName("systemMedium")
            FreeshellWidgetEntryView(entry: entry)
                .previewContext(WidgetPreviewContext(family: .systemLarge))
                .previewDisplayName("systemLarge")
            FreeshellWidgetEntryView(entry: FreeshellEntry(date: Date(), snapshot: nil))
                .previewContext(WidgetPreviewContext(family: .systemMedium))
                .previewDisplayName("empty")
        }
    }
}
