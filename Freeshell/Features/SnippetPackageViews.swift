import SwiftUI
import FreeshellKit

// MARK: - 片段包分享 / 导入（项20）
// JSON 文件 + 二维码双通道，复用既有 QRCode 生成与 QRScannerView 扫码。
// 包内只有名称/命令/分组/说明，{{变量}} 原样保留，无任何凭据。
// 导入先预览勾选，重名/同命令冲突逐条选跳过/覆盖/改名（默认跳过）。

/// 分享片段包：勾选片段 → 分享 JSON 文件或出示二维码（过大提示走文件）。
struct SnippetPackageShareView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    /// 预选片段（单条分享时传入）；nil 表示默认全选。
    var preselectedIDs: Set<UUID>?
    var onDone: () -> Void

    @State private var selectedIDs: Set<UUID> = []
    @State private var didInitSelection = false
    @State private var packageName = ""
    @State private var shareURL: URL?
    @State private var qrPayload: String?
    @State private var alertText: String?

    private var selectedSnippets: [Snippet] {
        state.snippets.filter { selectedIDs.contains($0.id) }
    }

    private var package: SnippetPackage {
        SnippetPackageCodec.makePackage(name: packageName,
                                        snippets: selectedSnippets)
    }

    private var qrByteCount: Int {
        SnippetPackageCodec.qrPayloadByteCount(package)
    }

    private var qrTooLarge: Bool {
        qrByteCount > SnippetPackageCodec.maxQRPayloadBytes
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(lm.t("snippets.package.name")),
                        footer: Text(lm.t("snippets.package.note"))) {
                    TextField(lm.t("snippets.package.name.placeholder"),
                              text: $packageName)
                }
                Section(header: HStack {
                    Text(lm.tf("snippets.package.selected", selectedIDs.count))
                    Spacer()
                    Button(lm.t("snippets.package.select.all")) {
                        selectedIDs = Set(state.snippets.map { $0.id })
                    }
                    .font(.caption)
                    Button(lm.t("snippets.package.select.none")) {
                        selectedIDs = []
                    }
                    .font(.caption)
                }) {
                    ForEach(state.snippets) { snippet in
                        HStack(spacing: 10) {
                            Image(systemName: selectedIDs.contains(snippet.id)
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(snippet.name)
                                Text(snippet.command)
                                    .font(.caption).foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if !snippet.variables.isEmpty {
                                Text(snippet.variables
                                        .map { "{{\($0)}}" }
                                        .joined(separator: " "))
                                    .font(.caption2).foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { toggle(snippet.id) }
                    }
                }
                Section(footer: Text(qrTooLarge
                                     ? lm.tf("snippets.package.qr.toolarge",
                                             qrByteCount,
                                             SnippetPackageCodec.maxQRPayloadBytes)
                                     : lm.t("snippets.package.qr.hint"))) {
                    Button(action: shareFile) {
                        Label(lm.t("snippets.package.share.file"),
                              systemImage: "square.and.arrow.up")
                    }
                    .disabled(selectedIDs.isEmpty)
                    Button(action: showQRCode) {
                        Label(lm.t("snippets.package.share.qr"),
                              systemImage: "qrcode")
                    }
                    .disabled(selectedIDs.isEmpty)
                }
            }
            .fsContentWidth(760)
            .navigationBarTitle(lm.t("snippets.package.share"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.close")) { onDone() })
            .sheet(item: $shareURL) { url in ShareSheet(items: [url]) }
            .sheet(isPresented: Binding(get: { qrPayload != nil },
                                         set: { if !$0 { qrPayload = nil } })) {
                qrSheet
            }
            .alert(isPresented: Binding(get: { alertText != nil },
                                         set: { if !$0 { alertText = nil } })) {
                Alert(title: Text(lm.t("common.error")),
                      message: Text(alertText ?? ""),
                      dismissButton: .default(Text(lm.t("common.ok"))))
            }
            .onAppear {
                guard !didInitSelection else { return }
                didInitSelection = true
                selectedIDs = preselectedIDs
                    ?? Set(state.snippets.map { $0.id })
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var qrSheet: some View {
        NavigationView {
            VStack(spacing: 16) {
                if let qrPayload,
                   let image = QRCode.image(for: qrPayload, size: 720) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 320, maxHeight: 320)
                        .padding(12)
                        .background(Color.white)
                        .cornerRadius(12)
                }
                Text(lm.tf("snippets.package.qr.caption", selectedIDs.count))
                    .font(.caption).foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Text(lm.t("snippets.package.note"))
                    .font(.caption2).foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Button(action: {
                    // 先关二维码 sheet 再拉分享面板，避免双 sheet 冲突。
                    qrPayload = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        shareFile()
                    }
                }) {
                    Label(lm.t("snippets.package.share.file"),
                          systemImage: "square.and.arrow.up")
                }
                Spacer()
            }
            .padding(20)
            .fsContentWidth(560)
            .navigationBarTitle(lm.t("snippets.package.share.qr"),
                                displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.close")) {
                qrPayload = nil
            })
        }
    }

    private func toggle(_ id: UUID) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func shareFile() {
        do {
            let data = try SnippetPackageCodec.encodeFile(package)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("freeshell-snippets.json")
            try data.write(to: url, options: [.atomic])
            shareURL = url
        } catch {
            alertText = lm.t("snippets.package.export.failed")
        }
    }

    private func showQRCode() {
        do {
            qrPayload = try SnippetPackageCodec.qrPayload(package)
        } catch SnippetPackageError.tooLargeForQRCode(let count, let limit) {
            // 过大不硬生成密码：明确提示改用 JSON 文件分享。
            alertText = lm.tf("snippets.package.qr.toolarge", count, limit)
        } catch {
            alertText = lm.t("snippets.package.export.failed")
        }
    }
}

/// 导入预览：勾选要导入的片段，冲突逐条决策后一次性应用。
struct SnippetImportPreviewView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    var package: SnippetPackage
    var onDone: (SnippetImportSummary?) -> Void

    @State private var selectedIDs: Set<UUID> = []
    @State private var resolutions: [UUID: SnippetImportResolution] = [:]
    @State private var didInitSelection = false

    private var items: [SnippetImportItem] {
        SnippetImportPlanner.analyze(incoming: package.snippets,
                                     existing: state.snippets)
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(package.name.isEmpty
                                      ? lm.t("snippets.package.import.title")
                                      : package.name),
                        footer: Text(lm.t("snippets.package.import.note"))) {
                    HStack {
                        Text(lm.tf("snippets.package.selected",
                                   selectedIDs.count))
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button(lm.t("snippets.package.select.all")) {
                            selectedIDs = Set(package.snippets.map { $0.id })
                        }
                        .font(.caption)
                        Button(lm.t("snippets.package.select.none")) {
                            selectedIDs = []
                        }
                        .font(.caption)
                    }
                }
                Section {
                    ForEach(items) { item in
                        itemRow(item)
                    }
                }
            }
            .fsContentWidth(760)
            .navigationBarTitle(lm.t("snippets.package.import.title"),
                                displayMode: .inline)
            .navigationBarItems(
                leading: Button(lm.t("common.cancel")) { onDone(nil) },
                trailing: Button(lm.tf("snippets.package.import.do",
                                       selectedIDs.count)) {
                    applyImport()
                }
                .disabled(selectedIDs.isEmpty))
            .onAppear {
                guard !didInitSelection else { return }
                didInitSelection = true
                selectedIDs = Set(package.snippets.map { $0.id })
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    @ViewBuilder
    private func itemRow(_ item: SnippetImportItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: selectedIDs.contains(item.id)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.snippet.name)
                    Text(item.snippet.command)
                        .font(.caption).foregroundColor(.secondary)
                        .lineLimit(2)
                    if !item.snippet.group.isEmpty {
                        Text(item.snippet.group)
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    if !item.snippet.variables.isEmpty {
                        Text(lm.tf("snippets.package.variables",
                                   item.snippet.variables
                                       .map { "{{\($0)}}" }
                                       .joined(separator: " ")))
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }
                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if selectedIDs.contains(item.id) {
                    selectedIDs.remove(item.id)
                } else {
                    selectedIDs.insert(item.id)
                }
            }
            if let kind = item.conflictKind {
                Label(conflictText(kind: kind, existingName: item.existingName),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundColor(.orange)
                if selectedIDs.contains(item.id) {
                    Picker(lm.t("snippets.package.conflict.resolution"),
                           selection: Binding(
                            get: { resolutions[item.id] ?? .skip },
                            set: { resolutions[item.id] = $0 })) {
                        Text(lm.t("snippets.package.resolution.skip"))
                            .tag(SnippetImportResolution.skip)
                        Text(lm.t("snippets.package.resolution.overwrite"))
                            .tag(SnippetImportResolution.overwrite)
                        Text(lm.t("snippets.package.resolution.rename"))
                            .tag(SnippetImportResolution.rename)
                    }
                    .pickerStyle(SegmentedPickerStyle())
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func conflictText(kind: SnippetImportConflictKind,
                              existingName: String?) -> String {
        switch kind {
        case .sameName:
            return lm.tf("snippets.package.conflict.name", existingName ?? "")
        case .sameCommand:
            return lm.tf("snippets.package.conflict.command", existingName ?? "")
        case .duplicate:
            return lm.tf("snippets.package.conflict.duplicate", existingName ?? "")
        }
    }

    private func applyImport() {
        let (snippets, summary) = SnippetImportPlanner.apply(
            incoming: package.snippets, selectedIDs: selectedIDs,
            resolutions: resolutions, to: state.snippets)
        state.snippets = snippets
        state.save()
        onDone(summary)
    }
}
