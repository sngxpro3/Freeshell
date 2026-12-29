import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SwiftTerm
import FreeshellKit

extension UIColor {
    /// 从 `#RRGGBB` 构造；非法时回退黑色。
    convenience init(hex: String) {
        let rgb = TerminalThemePalette.rgbComponents(hex) ?? (0, 0, 0)
        self.init(red: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255,
                  blue: CGFloat(rgb.blue) / 255, alpha: 1)
    }
}

/// 终端主题（App 层）：包装 FreeshellKit 的 TerminalThemePalette，
/// 提供 UIColor 与 SwiftTerm ANSI 调色板。内置与导入主题共用。
struct TerminalTheme: Identifiable, Equatable {
    let palette: TerminalThemePalette

    var id: String { palette.id }
    var nameKey: String { palette.nameKey ?? "" }
    var displayName: String { palette.name }
    /// 内置主题走本地化名，导入主题用其自带名称。
    func label(_ lm: LanguageManager) -> String {
        nameKey.isEmpty ? displayName : lm.t(nameKey)
    }
    var background: UIColor { UIColor(hex: palette.background) }
    var foreground: UIColor { UIColor(hex: palette.foreground) }
    var cursor: UIColor { UIColor(hex: palette.cursor) }

    /// 16 色 ANSI 调色板（SwiftTerm Color，8 位分量构造）。
    var ansiColors: [SwiftTerm.Color] {
        palette.ansiColors.map { hex in
            let rgb = TerminalThemePalette.rgbComponents(hex) ?? (0, 0, 0)
            return SwiftTerm.Color(red8: UInt16(rgb.red), green8: UInt16(rgb.green),
                                   blue8: UInt16(rgb.blue))
        }
    }

    static func == (lhs: TerminalTheme, rhs: TerminalTheme) -> Bool {
        lhs.palette == rhs.palette
    }

    static func all(custom: [TerminalThemePalette] = []) -> [TerminalTheme] {
        TerminalThemeCatalog.all(custom: custom).map(TerminalTheme.init)
    }

    static func theme(id: String, custom: [TerminalThemePalette] = []) -> TerminalTheme {
        let palette = TerminalThemeCatalog.palette(id: id, custom: custom)
            ?? TerminalThemeCatalog.resolve(hostThemeID: "", globalThemeID: id, custom: custom)
        return TerminalTheme(palette: palette)
    }

    /// 最终生效主题：每主机（空=跟随全局）> 全局 > 兜底。
    static func resolved(hostThemeID: String, globalThemeID: String,
                         custom: [TerminalThemePalette] = []) -> TerminalTheme {
        TerminalTheme(palette: TerminalThemeCatalog.resolve(
            hostThemeID: hostThemeID, globalThemeID: globalThemeID, custom: custom))
    }
}


// MARK: - 统一设计语言（主机 / 设置 / 监控共用，iOS 14 兼容）

/// 全 App 共用的卡片、留白与图标层级常量，避免各页各写一套样式。
enum FSDesign {
    static let cornerRadius: CGFloat = 16
    /// 卡片底色：分组背景之上的次级底色，深浅色自动适配。
    static var cardBackground: SwiftUI.Color { SwiftUI.Color(.secondarySystemGroupedBackground) }
    /// 页面底色（分组灰），与 List/Form 的 insetGrouped 底色一致。
    static var pageBackground: SwiftUI.Color { SwiftUI.Color(.systemGroupedBackground) }
    static var border: SwiftUI.Color { SwiftUI.Color(.separator).opacity(0.35) }
}

/// 圆角图标底座：统一图标层级，tint 区分功能类别。
struct FSIconTile: View {
    var systemName: String
    var tint: SwiftUI.Color = .accentColor
    var size: CGFloat = 36
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28)
                .fill(tint.opacity(0.14))
            Image(systemName: systemName)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundColor(tint)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 分组标题：小图标 + 半粗标题，替代默认全大写灰字表头。
struct FSSectionHeader: View {
    var title: String
    var icon: String?
    var tint: SwiftUI.Color = .accentColor
    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption).foregroundColor(tint)
            }
            Text(title)
                .font(.subheadline).fontWeight(.semibold)
                .foregroundColor(.primary)
            Spacer()
        }
        .textCase(nil)
        .padding(.top, 6)
        .accessibilityAddTraits(.isHeader)
    }
}

struct FSCardModifier: ViewModifier {
    var padding: CGFloat = 14
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(FSDesign.cardBackground)
            .cornerRadius(FSDesign.cornerRadius)
            .overlay(RoundedRectangle(cornerRadius: FSDesign.cornerRadius)
                        .stroke(FSDesign.border, lineWidth: 0.5))
    }
}

extension View {
    /// 卡片化：统一内边距、底色、圆角与描边。
    func fsCard(padding: CGFloat = 14) -> some View {
        modifier(FSCardModifier(padding: padding))
    }
    /// 宽屏（iPad / Duo 展开）限制内容最大宽度并居中，小屏无影响。
    func fsContentWidth(_ maxWidth: CGFloat = 760) -> some View {
        frame(maxWidth: maxWidth).frame(maxWidth: .infinity)
    }
}

/// 状态小徽标（如延迟 ms、更新时间）。
struct FSPillBadge: View {
    var text: String
    var tint: SwiftUI.Color = .accentColor
    var body: some View {
        Text(text)
            .font(.caption2).fontWeight(.semibold)
            .foregroundColor(tint)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tint.opacity(0.13))
            .cornerRadius(20)
            .lineLimit(1)
    }
}

/// 整行可点的操作卡（首次引导、频道入口等共用）。
struct FSActionRow: View {
    var icon: String
    var tint: SwiftUI.Color = .accentColor
    var title: String
    var subtitle: String?
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                FSIconTile(systemName: icon, tint: tint, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline).fontWeight(.semibold)
                        .foregroundColor(.primary)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundColor(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding(12)
            .background(FSDesign.cardBackground)
            .cornerRadius(FSDesign.cornerRadius)
            .overlay(RoundedRectangle(cornerRadius: FSDesign.cornerRadius)
                        .stroke(FSDesign.border, lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

struct PercentBar: View {
    var percent: Double
    var color: SwiftUI.Color = .green
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(SwiftUI.Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 4)
                    .fill(percent > 90 ? SwiftUI.Color.red : (percent > 70 ? SwiftUI.Color.orange : color))
                    .frame(width: geo.size.width * CGFloat(min(max(percent, 0), 100)) / 100)
            }
        }
        .frame(height: 6)
    }
}

struct MetricCard: View {
    var title: String
    var value: String
    var percent: Double?
    var subtitle: String?
    var icon: String?
    var tint: SwiftUI.Color = .accentColor
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(title).font(.caption).fontWeight(.semibold)
                    .foregroundColor(.secondary).lineLimit(1)
                Spacer()
                if let icon {
                    FSIconTile(systemName: icon, tint: tint, size: 26)
                }
            }
            Text(value).font(.title3).bold().lineLimit(1).minimumScaleFactor(0.7)
            if let percent {
                PercentBar(percent: percent, color: tint)
            }
            if let subtitle {
                Text(subtitle).font(.caption2).foregroundColor(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fsCard(padding: 12)
    }
}

struct EmptyStateView: View {
    var icon: String
    var title: String
    var message: String
    /// 可选主操作（如清除搜索）；不传则只有图文。
    var actionTitle: String?
    var action: (() -> Void)?
    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.accentColor.opacity(0.12))
                    .frame(width: 72, height: 72)
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .medium))
                    .foregroundColor(.accentColor)
            }
            Text(title).font(.title3).fontWeight(.semibold)
                .multilineTextAlignment(.center)
            Text(message).font(.subheadline).foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle).font(.subheadline).fontWeight(.semibold)
                        .padding(.horizontal, 18).padding(.vertical, 9)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(20)
                }
                .buttonStyle(PlainButtonStyle())
                .padding(.top, 2)
            }
        }
        .padding(24)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
    }
}

/// 分享面板（iOS 14 兼容）。
struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 文件选择（iOS 14 兼容）。调用方按用途传类型白名单
/// （导入配置/主题/字体/JSON 各自限定），默认仅 data/text。
struct DocumentPicker: UIViewControllerRepresentable {
    var contentTypes: [UTType] = [.data, .text]
    var onPick: (URL) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes.isEmpty ? [.data] : contentTypes,
            asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}

import QuickLook

/// QuickLook 预览（图片/PDF/文档），iOS 14 可用。
struct QuickLookPreview: UIViewControllerRepresentable {
    var url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// 多选文件选择器（批量上传）。
struct MultiDocumentPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .text],
                                                    asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

import CoreImage
import AVFoundation

/// 二维码生成（脱敏主机分享）。
enum QRCode {
    static func image(for payload: String, size: CGFloat = 260) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = size / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// 二维码扫码（相机），扫到即回调并停止。
/// 相机权限：未决定先请求；拒绝/受限时显示说明而非黑屏。
struct QRScannerView: UIViewControllerRepresentable {
    var deniedText: String = "Camera access is off. Allow it in Settings to scan QR codes."
    var onScan: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan) }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession(in: controller, context: context)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted {
                        startSession(in: controller, context: context)
                    } else {
                        showDenied(in: controller)
                    }
                }
            }
        default:
            showDenied(in: controller)
        }
        return controller
    }

    private func showDenied(in controller: UIViewController) {
        let label = UILabel()
        label.text = deniedText
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
            label.leadingAnchor.constraint(
                equalTo: controller.view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(
                equalTo: controller.view.trailingAnchor, constant: -24)
        ])
    }

    private func startSession(in controller: UIViewController,
                              context: Context) {
        let session = AVCaptureSession()
        context.coordinator.session = session
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            showDenied(in: controller)
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            showDenied(in: controller)
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(context.coordinator, queue: .main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = controller.view.bounds
        context.coordinator.previewLayer = preview
        controller.view.layer.addSublayer(preview)
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.previewLayer?.frame = controller.view.bounds
    }

    static func dismantleUIViewController(_ controller: UIViewController,
                                          coordinator: Coordinator) {
        coordinator.session?.stopRunning()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let onScan: (String) -> Void
        var session: AVCaptureSession?
        var previewLayer: AVCaptureVideoPreviewLayer?
        private var delivered = false
        init(onScan: @escaping (String) -> Void) { self.onScan = onScan }

        func metadataOutput(_ output: AVCaptureMetadataOutput,
                            didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !delivered,
                  let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let value = object.stringValue else { return }
            delivered = true
            session?.stopRunning()
            onScan(value)
        }
    }
}
