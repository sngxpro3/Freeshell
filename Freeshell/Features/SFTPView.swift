import SwiftUI
import UniformTypeIdentifiers
import UIKit
import FreeshellKit

struct SFTPView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var service: SFTPService
    /// 收藏按主机隔离；nil 时收藏不可用（独立会话弹窗仍传 hostID）。
    var hostID: UUID?
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var renameTarget: RemoteFile?
    @State private var renameText = ""
    @State private var chmodTarget: RemoteFile?
    @State private var chmodText = "644"
    @State private var showUploadPicker = false
    @State private var shareURL: URL?
    @State private var shareURLs: [URL] = []
    @State private var editTarget: RemoteFile?
    @State private var editText = ""
    @State private var previewText: String?
    @State private var previewTitle = ""
    @State private var quickLookURL: URL?
    @State private var selectMode = false
    @State private var selectedPaths: Set<String> = []
    @State private var editLimitTarget: RemoteFile?
    @State private var editMeta: RemoteFile?
    @State private var editConflict = false
    @State private var editFocusLine: Int?
    @State private var highlightEnabled = true
    @State private var dropTargeted = false
    @State private var dropTargetPath: String?
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var searchModeIndex = 0
    @State private var searchHits: [RemoteSearchHit] = []
    @State private var searchTruncated = false
    @State private var searchRunning = false
    @State private var searchDone = false
    @State private var searchError: String?
    // 树状视图（v1.0.7）：模式记忆、展开集、子项缓存、加载中集、截断提示。
    @AppStorage("sftp.treeMode") private var treeMode = false
    @AppStorage("sftp.showHidden") private var showHidden = true
    @State private var treeExpanded: Set<String> = ["/"]
    @State private var treeChildren: [String: [RemoteFile]] = [:]
    @State private var treeLoading: Set<String> = []
    @State private var treeTruncated = false
    @State private var treeExpandingAll = false
    /// 树加载代次：刷新/失效/全部折叠后，迟到的节点加载结果丢弃。
    @State private var treeGeneration = GenerationCounter()
    /// 增量刷新防抖任务：连续保存/批量操作合并成一次父目录重拉。
    @State private var treeRefreshTask: Task<Void, Never>?
    /// 传输冲突策略（续传/覆盖/跳过/改名），上传下载共用并记忆。
    @AppStorage("sftp.conflictPolicy") private var conflictPolicyRaw =
        TransferConflictPolicy.resume.rawValue
    @State private var editTruncated = false
    @State private var previewTruncated = false
    /// 保存反馈（v1.0.10）：成功 toast 自动消失且不挡操作；
    /// 失败在编辑器内横幅明示原因并保留编辑内容可重试，
    /// 不再把所有失败都误报为「远端已变更」冲突。
    @State private var saveToastText: String?
    /// toast 代次（连发不被上一条定时误清，同终端页口径）。
    @State private var saveToastGeneration: Int = 0
    @State private var saveToastIsError = false
    /// 正在保存的文件路径：防重复点按；保存期间取消编辑、
    /// 打开另一文件时，完成回调按路径核对不误关新编辑器。
    @State private var editSavingPath: String?
    @State private var editSaveError: String?

    private var conflictPolicy: TransferConflictPolicy {
        TransferConflictPolicy(rawValue: conflictPolicyRaw) ?? .resume
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: { Task { await service.goUp() } }) {
                    Image(systemName: "arrow.up")
                }
                Text(service.currentPath)
                    .font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer()
                if service.isLoading { ProgressView() }
                Button(action: { refresh() }) {
                    Image(systemName: "arrow.clockwise")
                }
                Button(action: { setTreeMode(!treeMode) }) {
                    Image(systemName: treeMode
                          ? "list.bullet" : "list.bullet.indent")
                }
                .accessibilityLabel(lm.t(treeMode
                                         ? "sftp.view.list" : "sftp.view.tree"))
                Button(action: { showSearch = true }) {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel(lm.t("sftp.search.title"))
                Menu {
                    Button(action: { showNewFolder = true }) {
                        Label(lm.t("sftp.newfolder"), systemImage: "folder.badge.plus")
                    }
                    Button(action: { showUploadPicker = true }) {
                        Label(lm.t("sftp.upload"), systemImage: "arrow.up.doc")
                    }
                    Button(action: { showSearch = true }) {
                        Label(lm.t("sftp.search.title"), systemImage: "magnifyingglass")
                    }
                    if treeMode {
                        Button(action: { expandAllTree() }) {
                            Label(lm.t("sftp.tree.expandAll"),
                                  systemImage: "chevron.down.circle")
                        }
                        Button(action: { collapseAllTree() }) {
                            Label(lm.t("sftp.tree.collapseAll"),
                                  systemImage: "chevron.right.circle")
                        }
                    }
                    Section(header: Text(lm.t("sftp.conflict.policy"))) {
                        ForEach(TransferConflictPolicy.allCases,
                                id: \.rawValue) { policy in
                            Button(action: {
                                conflictPolicyRaw = policy.rawValue
                            }) {
                                Label(lm.t("sftp.conflict.policy.\(policy.rawValue)"),
                                      systemImage: conflictPolicy == policy
                                        ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                    Button(action: { showHidden.toggle() }) {
                        Label(lm.t(showHidden
                                    ? "sftp.hidden.hide" : "sftp.hidden.show"),
                              systemImage: showHidden ? "eye.slash" : "eye")
                    }
                    Button(action: toggleFavoriteCurrent) {
                        Label(lm.t(isCurrentFavorite
                                    ? "sftp.favorite.remove" : "sftp.favorite.add"),
                              systemImage: isCurrentFavorite ? "star.fill" : "star")
                    }
                    ForEach(favorites, id: \.self) { path in
                        Button(action: { Task { await service.navigate(to: path) } }) {
                            Label(path, systemImage: "star")
                        }
                    }
                    Button(action: {
                        selectMode.toggle()
                        selectedPaths = []
                    }) {
                        Label(lm.t(selectMode ? "sftp.select.done" : "sftp.select"),
                              systemImage: "checkmark.circle")
                    }
                    if selectMode, !selectedPaths.isEmpty {
                        Button(action: downloadSelected) {
                            Label(lm.tf("sftp.download.batch", selectedPaths.count),
                                  systemImage: "arrow.down.doc")
                        }
                        Button(action: confirmDeleteSelected) {
                            Label(lm.tf("sftp.delete.batch", selectedPaths.count),
                                  systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.secondary.opacity(0.08))

            if treeMode {
                breadcrumbBar
                if treeTruncated {
                    Text(lm.tf("sftp.tree.truncated",
                               SFTPTreePolicy.expandAllMaxNodes))
                        .font(.caption2).foregroundColor(.orange)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                }
            }

            dropHintBar

            if !service.transfers.isEmpty {
                VStack(spacing: 4) {
                    let queuedCount = service.transfers
                        .filter { $0.state == "queued" }.count
                    if queuedCount > 0 {
                        HStack {
                            Text(lm.tf("sftp.transfer.queuedCount",
                                       queuedCount))
                                .font(.caption2).foregroundColor(.secondary)
                            Spacer()
                        }
                    }
                    ScrollView {
                    VStack(spacing: 4) {
                    ForEach(visibleTransfers) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.isUpload ? "arrow.up.circle" : "arrow.down.circle")
                            Text(item.name).font(.caption).lineLimit(1)
                            ProgressView(value: item.progress)
                            Text(transferStatusText(item))
                                .font(.caption2).foregroundColor(.secondary)
                            if item.state == "running" || item.state == "queued" {
                                Button(action: { service.pauseTransfer(item.id) }) {
                                    Image(systemName: "pause.circle")
                                }
                            } else if item.state == "paused" {
                                Button(action: { service.resumeTransfer(item.id) }) {
                                    Image(systemName: "play.circle")
                                }
                            }
                            if !item.finished, !item.failed, item.state != "cancelled" {
                                Button(action: { service.cancelTransfer(item.id) }) {
                                    Image(systemName: "xmark.circle")
                                }
                                .foregroundColor(.red)
                            }
                        }
                    }
                    }
                    }
                    .frame(maxHeight: 132)
                    HStack {
                        Spacer()
                        Button(lm.t("sftp.transfer.clear")) {
                            service.clearFinishedTransfers()
                        }
                        .font(.caption2)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }

            contentView
            .fsContentWidth(920)
            .sftpDropIn(enabled: true, isTargeted: $dropTargeted) { providers in
                handleDrop(providers, toDirectory: nil)
            }
            .overlay(Group {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor, lineWidth: 2)
                        .background(Color.accentColor.opacity(0.05))
                }
            })

            if let error = service.errorText {
                Text(error).font(.caption).foregroundColor(.red)
                    .padding(8)
            }
        }
        .overlay(saveToast, alignment: .bottom)
        .onAppear {
            if treeMode { ensureTreeLoaded() }
        }
        .onChange(of: service.currentPath) { _ in
            if treeMode { syncTreeToCurrent() }
        }
        .onChange(of: service.treeInvalidationVersion) { _ in
            invalidateTreeCache()
        }
        .sheet(isPresented: $showUploadPicker) {
            MultiDocumentPicker { urls in
                showUploadPicker = false
                Task { await service.uploadBatch(localURLs: urls, policy: conflictPolicy) }
            }
        }
        .sheet(item: $quickLookURL) { url in
            QuickLookPreview(url: url)
        }
        .sheet(item: $shareURL) { url in
            ShareSheet(items: [url])
        }
        .sheet(isPresented: Binding(
            get: { !shareURLs.isEmpty },
            set: { if !$0 { shareURLs = [] } })) {
            ShareSheet(items: shareURLs)
        }
        .sheet(item: $editTarget, onDismiss: {
            editFocusLine = nil
            editSaveError = nil
        }) { file in
            NavigationView {
                VStack(spacing: 0) {
                    if let editSaveError {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(editSaveError)
                                .font(.caption).foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(action: { self.editSaveError = nil }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .accessibilityLabel(lm.t("common.close"))
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.red.opacity(0.10))
                    }
                    if editTruncated {
                        Text(lm.t("sftp.edit.tooLarge"))
                            .font(.caption).foregroundColor(.orange)
                            .padding(8)
                    }
                    SyntaxHighlightTextView(
                        text: $editText,
                        language: SyntaxLanguage.detect(fileName: file.name),
                        isEditable: true,
                        highlightEnabled: highlightEnabled,
                        focusLine: editFocusLine)
                    Divider()
                    HStack(spacing: 8) {
                        Text(SyntaxLanguage.detect(fileName: file.name).displayName)
                            .font(.caption2).foregroundColor(.secondary)
                        if editText.count > SyntaxHighlighter.maxHighlightCharacters {
                            Text(lm.t("sftp.edit.highlight.large"))
                                .font(.caption2).foregroundColor(.orange)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button(lm.t(highlightEnabled
                                    ? "sftp.edit.highlight.off"
                                    : "sftp.edit.highlight.on")) {
                            highlightEnabled.toggle()
                        }
                        .font(.caption2)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
                .navigationBarTitle(file.name, displayMode: .inline)
                .navigationBarItems(
                    leading: Button(lm.t("common.cancel")) { editTarget = nil },
                    trailing: HStack(spacing: 8) {
                        if editSavingPath == file.path {
                            ProgressView()
                                .accessibilityLabel(lm.t("sftp.save.saving"))
                        }
                        Button(lm.t("common.save")) {
                            saveEdit(file: file, force: false)
                        }
                        .disabled(editTruncated
                                  || editSavingPath == file.path)
                    })
            }
            // 冲突确认挂在编辑器 sheet 内呈现：旧实现挂在父视图，
            // sheet 打开时 alert 可能被吞/排队，用户看不到确认。
            .alert(isPresented: $editConflict) {
                Alert(title: Text(lm.t("sftp.edit.conflict.title")),
                      message: Text(lm.t("sftp.edit.conflict")),
                      primaryButton: .destructive(Text(lm.t("sftp.edit.force"))) {
                          if let file = editTarget {
                              saveEdit(file: file, force: true)
                          }
                      },
                      secondaryButton: .cancel(Text(lm.t("common.cancel"))))
            }
        }
        .sheet(isPresented: $showNewFolder) {
            NavigationView {
                Form {
                    TextField(lm.t("sftp.newfolder"), text: $newFolderName)
                        .autocapitalization(.none).disableAutocorrection(true)
                    Button(lm.t("common.create")) {
                        let name = newFolderName.trimmingCharacters(in: .whitespaces)
                        Task { await service.createDirectory(name: name.isEmpty ? "new-folder" : name) }
                        newFolderName = ""
                        showNewFolder = false
                    }
                }
                .navigationBarTitle(lm.t("sftp.newfolder"), displayMode: .inline)
                .navigationBarItems(trailing: Button(lm.t("common.cancel")) { showNewFolder = false })
            }
        }
        .sheet(item: $renameTarget) { file in
            NavigationView {
                Form {
                    TextField(lm.t("sftp.rename"), text: $renameText)
                        .autocapitalization(.none).disableAutocorrection(true)
                    Button(lm.t("common.save")) {
                        Task { await service.rename(file: file, to: renameText) }
                        renameTarget = nil
                    }
                }
                .navigationBarTitle(lm.t("sftp.rename"), displayMode: .inline)
            }
        }
        .sheet(item: $chmodTarget) { file in
            NavigationView {
                Form {
                    TextField("644", text: $chmodText).keyboardType(.numberPad)
                    Button(lm.t("common.save")) {
                        Task { await service.chmod(file: file, mode: chmodText) }
                        chmodTarget = nil
                    }
                }
                .navigationBarTitle("chmod \(file.name)", displayMode: .inline)
            }
        }
        .sheet(isPresented: $showSearch) {
            searchSheet
        }
        .sheet(item: $editLimitTarget) { file in
            editLimitSheet(file)
        }
        .sheet(isPresented: Binding(get: { previewText != nil },
                                     set: { if !$0 { previewText = nil } })) {
            NavigationView {
                VStack(spacing: 0) {
                    if previewTruncated {
                        Text(lm.t("sftp.preview.truncated"))
                            .font(.caption).foregroundColor(.orange)
                            .padding(8)
                    }
                    SyntaxHighlightTextView(
                    text: .constant(previewText ?? ""),
                    language: SyntaxLanguage.detect(fileName: previewTitle),
                    isEditable: false,
                    highlightEnabled: highlightEnabled)
                    .navigationBarTitle(previewTitle, displayMode: .inline)
                }
            }
        }
    }

    /// 队列可见项：排队/运行/暂停全部显示，已结束只留最近几条。
    private var visibleTransfers: [TransferItem] {
        let indices = SFTPTransferPolicy.visibleQueueIndices(
            states: service.transfers.map { $0.state })
        return indices.map { service.transfers[$0] }
    }

    /// 隐藏文件开关（FinalShell 式）：关时过滤点文件，树与列表一致。
    private var visibleFiles: [RemoteFile] {
        showHidden ? service.files
            : service.files.filter { !$0.name.hasPrefix(".") }
    }

    /// 宽屏（iPad/Duo 展开/横屏）树与当前目录列表并排；
    /// 窄屏树占满内容区，可用顶部按钮折叠回列表（抽屉式切换）。
    @ViewBuilder
    private var contentView: some View {
        GeometryReader { geo in
            if treeMode && geo.size.width >= 700 {
                HStack(spacing: 0) {
                    treeList.frame(width: min(340, geo.size.width * 0.42))
                    Divider()
                    fileList
                }
            } else if treeMode {
                treeList
            } else {
                fileList
            }
        }
    }

    private var treeList: some View {
        ScrollViewReader { proxy in
            List {
                if treeChildren["/"] == nil {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(lm.t("sftp.tree.loading"))
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                ForEach(treeRows, id: \.file.path) { row in
                    treeRow(row).id(row.file.path)
                }
            }
            .listStyle(PlainListStyle())
            .onChange(of: service.currentPath) { path in
                // 导航后滚动定位到当前目录行（根目录定位到首行）。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    withAnimation {
                        if path == "/" {
                            if let first = treeRows.first?.file.path {
                                proxy.scrollTo(first, anchor: .top)
                            }
                        } else {
                            proxy.scrollTo(path, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var fileList: some View {
        List {
            ForEach(visibleFiles) { file in
                fileRow(file)
            }
        }
        .listStyle(PlainListStyle())
    }

    // MARK: - 树状视图（v1.0.7）

    private struct TreeRow {
        var file: RemoteFile
        var depth: Int
    }

    /// 可见行扁平化：永远从根 "/" 子项递归展开集，兄弟目录全部可见，
    /// 节点数封顶防卡死。逻辑收敛到 SFTPTreePolicy 便于单元测试。
    private var treeRows: [TreeRow] {
        var byPath: [String: RemoteFile] = [:]
        var childrenByParent: [String: [String]] = [:]
        for (parent, children) in treeChildren {
            let visible = children.filter {
                showHidden || !$0.name.hasPrefix(".")
            }
            childrenByParent[parent] = visible.map { $0.path }
            for child in visible { byPath[child.path] = child }
        }
        return SFTPTreePolicy.visibleRowPaths(
            childrenByParent: childrenByParent,
            expanded: treeExpanded,
            isDirectory: { byPath[$0]?.isDirectory ?? false }
        ).compactMap { row in
            byPath[row.path].map { TreeRow(file: $0, depth: row.depth) }
        }
    }

    @ViewBuilder
    private func treeRow(_ row: TreeRow) -> some View {
        HStack(spacing: 4) {
            Spacer().frame(width: CGFloat(row.depth) * 14)
            if row.file.isDirectory {
                Button(action: { toggleTreeNode(row.file) }) {
                    if treeLoading.contains(row.file.path) {
                        ProgressView().frame(width: 20, height: 20)
                    } else {
                        Image(systemName: treeExpanded.contains(row.file.path)
                              ? "chevron.down" : "chevron.right")
                            .font(.caption.bold())
                            .frame(width: 20, height: 28)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel(lm.t(treeExpanded.contains(row.file.path)
                                         ? "sftp.tree.collapse"
                                         : "sftp.tree.expand"))
            } else {
                Spacer().frame(width: 20)
            }
            fileRow(row.file)
        }
        .background(service.currentPath == row.file.path
                    ? Color.accentColor.opacity(0.08) : Color.clear)
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(SFTPTreePolicy.breadcrumbs(for: service.currentPath),
                        id: \.path) { crumb in
                    Button(action: {
                        Task { await service.navigate(to: crumb.path) }
                    }) {
                        Text(crumb.name)
                            .font(.caption.bold())
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(crumb.path == service.currentPath
                                        ? Color.accentColor.opacity(0.15)
                                        : Color.clear)
                            .cornerRadius(6)
                    }
                    .buttonStyle(PlainButtonStyle())
                    if crumb.path != service.currentPath {
                        Image(systemName: "chevron.right")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
        }
        .background(Color.secondary.opacity(0.05))
    }

    private func setTreeMode(_ enabled: Bool) {
        treeMode = enabled
        if enabled { ensureTreeLoaded() }
    }

    private func bumpTreeGeneration() {
        var generation = treeGeneration
        _ = generation.begin()
        treeGeneration = generation
    }

    private func refresh() {
        if treeMode {
            bumpTreeGeneration()
            let expanded = treeExpanded
            treeChildren = [:]
            treeLoading = []
            treeTruncated = false
            Task {
                await loadTreeNode("/")
                for path in expanded.sorted()
                where path != "/" && treeExpanded.contains(path) {
                    await loadTreeNode(path)
                }
                await service.reload()
            }
        } else {
            Task { await service.reload() }
        }
    }

    /// 远端变更后增量更新树（v1.0.9）：不再整树失效重读——
    /// 删除本地摘节点零请求；修改/保存/重命名/新建只重拉直接
    /// 父目录并 diff 合并，无变化不触发视图更新。展开状态、
    /// 滚动位置、当前目录高亮全部保留；连续操作 300ms 防抖合并。
    private func invalidateTreeCache() {
        let deleted = service.consumeTreeDeletions()
        let mutated = service.consumeTreeInvalidations()
        guard !deleted.isEmpty || !mutated.isEmpty else { return }

        // 删除：从父目录子项摘除 + 清自身/后代缓存与展开集。
        for path in deleted {
            let parent = SFTPTreePolicy.parentPath(of: path)
            if var siblings = treeChildren[parent] {
                siblings.removeAll { $0.path == path }
                treeChildren[parent] = siblings
            }
            for key in SFTPTreeIncrementalPolicy.cacheKeysToDropAfterDelete(
                deletedPath: path, cachedKeys: Set(treeChildren.keys)) {
                treeChildren.removeValue(forKey: key)
                treeLoading.remove(key)
            }
            treeExpanded = treeExpanded.filter {
                $0 != path && !$0.hasPrefix(path + "/")
            }
        }

        // 修改类：只重拉已缓存的直接父目录（未缓存的父目录
        // 本来就不可见，展开时自然懒加载新数据）。
        let parents = SFTPTreeIncrementalPolicy.parentDirectoriesToReload(
            mutatedPaths: mutated)
            .filter { treeChildren[$0] != nil }
        guard treeMode, !parents.isEmpty else { return }
        treeRefreshTask?.cancel()
        treeRefreshTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            for parent in parents.sorted() {
                guard !Task.isCancelled,
                      let fresh = await service.treeChildren(at: parent)
                else { continue }
                let merged = SFTPTreeIncrementalPolicy.mergedChildren(
                    old: treeChildren[parent] ?? [], new: fresh)
                if merged.changed {
                    treeChildren[parent] = merged.children
                }
            }
        }
    }

    private func ensureTreeLoaded() {
        treeExpanded.insert("/")
        Task {
            await loadTreeNode("/")
            syncTreeToCurrent()
        }
    }

    /// 当前目录变化（上箭头/点名称/面包屑/收藏/OSC7/搜索）后同步：
    /// 树永远以根 "/" 为根，先确保根子项已加载（全部顶层目录可见），
    /// 再展开到当前目录的整条链并懒加载，不残留旧子树锚定。
    private func syncTreeToCurrent() {
        let chain = SFTPTreePolicy.expansionChain(for: service.currentPath)
        treeExpanded.insert("/")
        for path in chain { treeExpanded.insert(path) }
        Task {
            await loadTreeNode("/")
            for path in chain where path != "/" {
                await loadTreeNode(path)
            }
        }
    }

    @MainActor
    private func loadTreeNode(_ path: String, attempt: Int = 0) async {
        guard treeChildren[path] == nil, !treeLoading.contains(path) else { return }
        let token = treeGeneration.current
        treeLoading.insert(path)
        let children = await service.treeChildren(at: path)
        treeLoading.remove(path)
        // 刷新/失效/折叠后迟到的结果丢弃，不回填旧缓存；
        // 节点仍展开则按新代次重加载一次，避免展开却无子项。
        guard treeGeneration.isCurrent(token) else {
            if attempt == 0, treeExpanded.contains(path),
               treeChildren[path] == nil {
                await loadTreeNode(path, attempt: 1)
            }
            return
        }
        if let children {
            treeChildren[path] = children
        } else if path != "/" {
            treeExpanded.remove(path)
        }
    }

    private func toggleTreeNode(_ file: RemoteFile) {
        if treeExpanded.contains(file.path) {
            treeExpanded.remove(file.path)
        } else if SFTPTreePolicy.canExpand(path: file.path) {
            treeExpanded.insert(file.path)
            Task { await loadTreeNode(file.path) }
        } else {
            treeTruncated = true
        }
    }

    /// 全部展开：从根 BFS，深度/节点双上限，超出截断提示。
    private func expandAllTree() {
        guard !treeExpandingAll else { return }
        treeExpandingAll = true
        treeTruncated = false
        let token = treeGeneration.current
        Task { @MainActor in
            var queue = ["/"]
            var visited: Set<String> = []
            var loaded = 0
            while !queue.isEmpty {
                // 全部折叠/刷新后停止展开，不与用户操作打架；
                // visited 防符号链接环路重复入队。
                guard treeGeneration.isCurrent(token) else { break }
                let path = queue.removeFirst()
                guard visited.insert(path).inserted else { continue }
                await loadTreeNode(path)
                treeExpanded.insert(path)
                for child in treeChildren[path] ?? [] where child.isDirectory {
                    loaded += 1
                    if SFTPTreePolicy.expandAllShouldDescend(
                        path: child.path, loadedNodes: loaded) {
                        queue.append(child.path)
                    } else {
                        treeTruncated = true
                    }
                }
                if loaded >= SFTPTreePolicy.expandAllMaxNodes {
                    treeTruncated = true
                    break
                }
            }
            treeExpandingAll = false
        }
    }

    private func collapseAllTree() {
        // 全部折叠只保留根层可见；不再 syncTreeToCurrent
        // 把当前目录链重新展开（旧逻辑导致折叠无效）。
        bumpTreeGeneration()
        treeExpandingAll = false
        treeExpanded = SFTPTreePolicy.collapsedExpansion()
        treeTruncated = false
        Task { await loadTreeNode("/") }
    }

    private func fileRow(_ file: RemoteFile) -> some View {
        HStack(spacing: 10) {
            if selectMode {
                Image(systemName: selectedPaths.contains(file.path)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(.accentColor)
            }
            Image(systemName: file.isSymlink
                  ? "link"
                  : (file.isDirectory ? "folder.fill" : iconFor(file.name)))
                .foregroundColor(file.isDirectory ? .accentColor : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(1)
                Text(fileSubtitle(file))
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if let permissions = file.permissions {
                Text(String(format: "%o", permissions & 0o777))
                    .font(.caption2).foregroundColor(.secondary)
            }
        }
        .contentShape(Rectangle())
        .background(dropTargetPath == file.path
                    ? Color.accentColor.opacity(0.12) : Color.clear)
        .sftpDragOut(enabled: !file.isDirectory && !selectMode) {
            dragProvider(for: file)
        }
        .sftpDropIn(enabled: file.isDirectory,
                    isTargeted: Binding(
                        get: { dropTargetPath == file.path },
                        set: { targeted in
                            if targeted {
                                dropTargetPath = file.path
                            } else if dropTargetPath == file.path {
                                dropTargetPath = nil
                            }
                        })) { providers in
            handleDrop(providers, toDirectory: file.path)
        }
        .onTapGesture {
            if selectMode {
                if selectedPaths.contains(file.path) {
                    selectedPaths.remove(file.path)
                } else {
                    selectedPaths.insert(file.path)
                }
            } else if file.isDirectory {
                Task { await service.navigate(to: file.path) }
            } else {
                preview(file)
            }
        }
        .contextMenu {
            Button(action: {
                if file.isDirectory {
                    Task { await service.navigate(to: file.path) }
                } else {
                    preview(file)
                }
            }) { Label(lm.t("sftp.open"), systemImage: "arrow.up.forward.app") }
            if !file.isDirectory {
                Button(action: {
                    Task {
                        if let url = await service.download(file: file, policy: conflictPolicy) {
                            shareURL = url
                        }
                    }
                }) { Label(lm.t("sftp.download"), systemImage: "arrow.down.doc") }
                Button(action: { edit(file) }) {
                    Label(lm.t("sftp.edit"), systemImage: "pencil")
                }
            }
            Button(action: {
                renameText = file.name
                renameTarget = file
            }) { Label(lm.t("sftp.rename"), systemImage: "text.cursor") }
            Button(action: {
                chmodText = String(format: "%o", (file.permissions ?? 0o644) & 0o777)
                chmodTarget = file
            }) { Label("chmod", systemImage: "lock") }
            Button(action: { confirmDelete(file) }) {
                Label(lm.t("common.delete"), systemImage: "trash")
            }
        }
    }

    private func fileSubtitle(_ file: RemoteFile) -> String {
        if file.isSymlink {
            let target = file.linkTarget.map { " → \($0)" } ?? ""
            return lm.t("sftp.symlink") + target
        }
        if file.isDirectory { return lm.t("sftp.folder") }
        return "\(FreeshellFormat.bytes(file.size))"
            + (file.modifiedAt.map { " · " + dateText($0) } ?? "")
    }

    private func isTextFile(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        let textExts = ["txt", "log", "md", "json", "yml", "yaml", "toml", "ini", "conf",
                        "sh", "py", "js", "ts", "swift", "c", "h", "cpp", "go", "rs",
                        "xml", "html", "css", "rb", "php", "java", "kt", "sql",
                        "dockerfile", "gitignore", "env", "plist", "svg", "csv"]
        return textExts.contains(ext)
            || ["dockerfile", "makefile", ".gitignore", ".env"]
                .contains(name.lowercased())
    }

    private func preview(_ file: RemoteFile) {
        if isTextFile(file.name) || file.size < 256 * 1024 {
            Task {
                if let checked = try? await service.readTextChecked(file: file) {
                    await MainActor.run {
                        previewTitle = file.name
                        previewTruncated = checked.truncated
                        previewText = checked.text
                    }
                }
            }
        } else {
            // 图片/PDF/其他文档：下载后 QuickLook 预览。
            Task {
                if let url = await service.download(file: file, policy: conflictPolicy) {
                    await MainActor.run { quickLookURL = url }
                }
            }
        }
    }

    private func edit(_ file: RemoteFile, focusLine: Int? = nil) {
        // 超限先弹窗提醒（文件大小/当前上限/调整入口），不静默失败。
        if SFTPTransferPolicy.exceedsEditLimit(
            fileSize: file.size, limitMB: state.settings.sftpEditLimitMB) {
            editLimitTarget = file
            return
        }
        Task {
            do {
                // readTextWithMeta 读满截断即抛错：超限文件只读到
                // 前半段，打开编辑保存会截断远端，必须拒绝且可见。
                let result = try await service.readTextWithMeta(
                    file: file, limitMB: state.settings.sftpEditLimitMB)
                await MainActor.run {
                    editText = result.text
                    editMeta = result.meta
                    editTruncated = false
                    editSaveError = nil
                    editFocusLine = focusLine
                    editTarget = file
                }
            } catch {
                await MainActor.run {
                    service.errorText = error.localizedDescription
                }
            }
        }
    }

    /// 超限提醒 + 调整入口：显示大小与上限，步进 1–20MB 写回设置，
    /// 调高后可直接重试编辑（与设置页同一字段）。
    private func editLimitSheet(_ file: RemoteFile) -> some View {
        NavigationView {
            Form {
                Text(lm.tf("sftp.edit.tooLarge.detail",
                           FreeshellFormat.bytes(file.size),
                           FreeshellFormat.bytes(UInt64(
                               SFTPTransferPolicy.editLimitBytes(
                                   mb: state.settings.sftpEditLimitMB)))))
                Stepper(value: Binding(
                    get: { state.settings.sftpEditLimitMB },
                    set: { state.settings.sftpEditLimitMB =
                        SFTPTransferPolicy.clampedEditLimitMB($0); state.save() }),
                        in: SFTPTransferPolicy.editLimitMinMB...SFTPTransferPolicy.editLimitMaxMB,
                        step: 1) {
                    Text(lm.tf("settings.sftp.edit.limit",
                               state.settings.sftpEditLimitMB))
                }
                Text(lm.t("settings.sftp.edit.limit.note"))
                    .font(.caption).foregroundColor(.secondary)
                Button(lm.t("sftp.edit")) {
                    editLimitTarget = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        edit(file)
                    }
                }
                .disabled(SFTPTransferPolicy.exceedsEditLimit(
                    fileSize: file.size,
                    limitMB: state.settings.sftpEditLimitMB))
            }
            .navigationBarTitle(lm.t("sftp.edit.adjustLimit"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.cancel")) {
                editLimitTarget = nil
            })
        }
    }

    // MARK: - 删除确认（UIKit 呈现）

    /// 删除确认走 UIKit UIAlertController：本视图同挂多个 SwiftUI
    /// sheet/alert，.alert(item:) 与之冲突导致点删除无反应（v1.0.8
    /// 实机“删除无效”主因）。UIKit 从顶层 VC 呈现不受影响。
    private func confirmDelete(_ file: RemoteFile) {
        presentDeleteConfirm(
            message: lm.tf("sftp.delete.confirm", file.name)) {
            Task { await service.delete(file: file) }
        }
    }

    private func confirmDeleteSelected() {
        var byPath: [String: RemoteFile] = [:]
        for file in service.files { byPath[file.path] = file }
        for children in treeChildren.values {
            for file in children { byPath[file.path] = file }
        }
        let targets = selectedPaths.compactMap { byPath[$0] }
        guard !targets.isEmpty else { return }
        presentDeleteConfirm(
            message: lm.tf("sftp.delete.batch.confirm", targets.count)) {
            selectMode = false
            selectedPaths = []
            Task { await service.deleteBatch(files: targets) }
        }
    }

    private func presentDeleteConfirm(message: String,
                                      onConfirm: @escaping () -> Void) {
        let title = lm.t("common.danger.confirm.title")
        let deleteTitle = lm.t("common.delete")
        let cancelTitle = lm.t("common.cancel")
        // 等 contextMenu/菜单收起动画结束再呈现，避免被吞。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard let presenter = Self.topViewController() else { return }
            let alert = UIAlertController(title: title, message: message,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel))
            alert.addAction(UIAlertAction(title: deleteTitle,
                                          style: .destructive) { _ in
                onConfirm()
            })
            presenter.present(alert, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        var top = scenes.flatMap { $0.windows }
            .first { $0.isKeyWindow }?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    /// 保存反馈 toast：底部胶囊、自动消失、allowsHitTesting(false)
    /// 不挡列表操作；失败原因较长时停留更久（见 showSaveToast）。
    @ViewBuilder
    private var saveToast: some View {
        if let saveToastText {
            HStack(spacing: 6) {
                Image(systemName: saveToastIsError
                      ? "exclamationmark.triangle.fill"
                      : "checkmark.circle.fill")
                    .foregroundColor(saveToastIsError ? .orange : .green)
                Text(saveToastText)
                    .font(.caption)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Color.black.opacity(0.78))
            .foregroundColor(.white)
            .cornerRadius(999)
            .padding(.horizontal, 24)
            .padding(.bottom, 18)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func showSaveToast(_ text: String, isError: Bool = false,
                               duration: Double = 2.4) {
        saveToastIsError = isError
        withAnimation(.easeInOut(duration: 0.2)) { saveToastText = text }
        saveToastGeneration += 1
        let generation = saveToastGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            guard saveToastGeneration == generation else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                saveToastText = nil
            }
        }
    }

    private func saveEdit(file: RemoteFile, force: Bool) {
        // 快照文本/元数据：保存期间取消并打开另一文件，
        // 不把新文件的文本写进旧路径。
        let text = editText
        let meta = editMeta
        let truncated = editTruncated
        editSavingPath = file.path
        editSaveError = nil
        Task {
            do {
                try await service.writeText(file: file, text: text,
                                            openedMeta: meta, force: force,
                                            truncated: truncated)
                await MainActor.run {
                    if editSavingPath == file.path { editSavingPath = nil }
                    // 只关仍打开着的同一文件编辑器，不误关新打开的。
                    if editTarget?.path == file.path { editTarget = nil }
                    showSaveToast(lm.tf("sftp.save.success", file.name))
                }
            } catch {
                await MainActor.run {
                    if editSavingPath == file.path { editSavingPath = nil }
                    // 冲突与普通失败分离：writeText 冲突时抛的正是
                    // sftp.edit.conflict 文案（force 时不会再抛冲突）；
                    // 其余失败（未连接/超限/传输不完整/权限等）明示
                    // 原因且保留编辑器，不再一律弹冲突确认。
                    let reason = error.localizedDescription
                    let isConflict = !force
                        && reason == lm.t("sftp.edit.conflict")
                    if editTarget?.path == file.path {
                        if isConflict {
                            editConflict = true
                        } else {
                            editSaveError = lm.tf("sftp.save.failed", reason)
                        }
                    } else {
                        // 编辑器已关闭：原因以 toast 告知，不静默吞掉。
                        showSaveToast(lm.tf("sftp.save.failed", reason),
                                      isError: true, duration: 4.5)
                    }
                }
            }
        }
    }


    // MARK: - 拖放（iOS 16+，低版本退化为菜单上传/下载）

    @ViewBuilder
    private var dropHintBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.draw")
            if #available(iOS 16.0, *) {
                Text(lm.t("sftp.drop.hint"))
            } else {
                Text(lm.t("sftp.drop.unsupported"))
            }
            Spacer()
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    /// 拖出下载：文件尚未在本地，靠 NSItemProvider 的文件表示
    /// 懒加载——落点真正索取时才经传输队列下载。目录不支持拖出
    /// （需打包压缩，超出本项范围），仍用菜单批量下载。
    private func dragProvider(for file: RemoteFile) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = sanitizedFileName(file.name)
        let ext = (file.name as NSString).pathExtension
        let typeID = UTType(filenameExtension: ext)?.identifier
            ?? UTType.data.identifier
        let service = self.service
        let failureText = lm.t("sftp.drop.download.failed")
        provider.registerFileRepresentation(
            forTypeIdentifier: typeID, fileOptions: [], visibility: .all
        ) { completion in
            let progress = Progress(totalUnitCount: 1)
            Task { @MainActor in
                if let url = await service.download(file: file, policy: conflictPolicy) {
                    progress.completedUnitCount = 1
                    completion(url, false, nil)
                } else {
                    completion(nil, false, NSError(
                        domain: "FreeshellSFTP", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: failureText]))
                }
            }
            return progress
        }
        return provider
    }

    /// 拖入上传：从「文件」等 App 拖入，落到当前目录或目标目录行。
    /// 单次上限 20 个；每个文件先复制到临时目录（拖放提供的 URL
    /// 在回调结束后即失效），同名自动改名避免互相覆盖。
    private func handleDrop(_ providers: [NSItemProvider],
                            toDirectory: String?) -> Bool {
        guard !providers.isEmpty else { return false }
        let limit = 20
        if providers.count > limit {
            service.errorText = lm.tf("sftp.drop.tooMany", limit)
        }
        let accepted = Array(providers.prefix(limit))
        Task {
            var urls: [URL] = []
            var usedNames: Set<String> = []
            var failed = 0
            for provider in accepted {
                let name = dedupedDropName(provider.suggestedName ?? "file",
                                           usedNames: &usedNames)
                if let url = await loadDroppedFile(provider, name: name) {
                    urls.append(url)
                } else {
                    failed += 1
                }
            }
            if failed > 0 {
                await MainActor.run {
                    service.errorText = lm.tf("sftp.drop.failed", failed)
                }
            }
            if !urls.isEmpty {
                await service.uploadBatch(localURLs: urls,
                                          policy: conflictPolicy,
                                          toDirectory: toDirectory)
            }
            for url in urls {
                try? FileManager.default.removeItem(
                    at: url.deletingLastPathComponent())
            }
        }
        return true
    }

    private func dedupedDropName(_ suggested: String,
                                 usedNames: inout Set<String>) -> String {
        let baseName = sanitizedFileName(suggested)
        var name = baseName
        var counter = 2
        while usedNames.contains(name.lowercased()) {
            let ns = baseName as NSString
            let ext = ns.pathExtension
            name = ext.isEmpty
                ? "\(ns.deletingPathExtension) (\(counter))"
                : "\(ns.deletingPathExtension) (\(counter)).\(ext)"
            counter += 1
        }
        usedNames.insert(name.lowercased())
        return name
    }

    private func loadDroppedFile(_ provider: NSItemProvider,
                                 name: String) async -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("freeshell-drop-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent(name)
        // 文件夹拖入没有 data 表示，loadFileRepresentation 会失败，
        // 计入 failed 提示，不静默吞掉。
        let copied: Bool = await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(
                forTypeIdentifier: UTType.data.identifier
            ) { url, _ in
                guard let url else {
                    continuation.resume(returning: false)
                    return
                }
                do {
                    try FileManager.default.createDirectory(
                        at: directory, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
        if copied { return destination }
        // 兜底：只有 fileURL 表示的来源（如部分第三方 App）。
        let urlCopied: Bool = await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: URL.self) { object, _ in
                guard let url = object as? URL, url.isFileURL else {
                    continuation.resume(returning: false)
                    return
                }
                let accessing = url.startAccessingSecurityScopedResource()
                defer {
                    if accessing { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    try FileManager.default.createDirectory(
                        at: directory, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
        return urlCopied ? destination : nil
    }

    /// 文件名净化：防路径穿越与空名（远端文件名 / 拖放建议名都不可信）。
    private func sanitizedFileName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name == "." || name == ".." { name = "file" }
        if name.count > 200 { name = String(name.prefix(200)) }
        return name
    }

    // MARK: - 远程搜索（find / grep）

    private var searchSheet: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("", selection: $searchModeIndex) {
                    Text(lm.t("sftp.search.mode.filename")).tag(0)
                    Text(lm.t("sftp.search.mode.content")).tag(1)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 12).padding(.top, 10)

                HStack(spacing: 8) {
                    TextField(lm.t(searchModeIndex == 0
                                   ? "sftp.search.placeholder.filename"
                                   : "sftp.search.placeholder.content"),
                              text: $searchQuery,
                              onCommit: runSearch)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    Button(lm.t("sftp.search.run"), action: runSearch)
                        .disabled(searchRunning
                                  || searchQuery.trimmingCharacters(
                                        in: .whitespaces).isEmpty)
                }
                .padding(12)

                Text(lm.tf("sftp.search.scope", service.currentPath))
                    .font(.caption2).foregroundColor(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)

                if searchRunning {
                    ProgressView().padding()
                }
                if let searchError {
                    Text(searchError).font(.caption).foregroundColor(.red)
                        .padding(12)
                }

                List {
                    ForEach(searchHits) { hit in
                        Button(action: { openSearchHit(hit) }) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(hit.name).lineLimit(1)
                                    if let line = hit.line {
                                        Text(lm.tf("sftp.search.line", line))
                                            .font(.caption2)
                                            .foregroundColor(.accentColor)
                                    }
                                }
                                Text(hit.path)
                                    .font(.caption2).foregroundColor(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                                if let snippet = hit.snippet, !snippet.isEmpty {
                                    Text(snippet)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .foregroundColor(.primary)
                    }
                    if searchTruncated {
                        Text(lm.tf("sftp.search.truncated", searchHits.count))
                            .font(.caption2).foregroundColor(.orange)
                    } else if searchDone, searchHits.isEmpty, !searchRunning {
                        Text(lm.t("sftp.search.empty"))
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                .listStyle(PlainListStyle())
            }
            .navigationBarTitle(lm.t("sftp.search.title"), displayMode: .inline)
            .navigationBarItems(
                trailing: Button(lm.t("common.cancel")) { showSearch = false })
        }
    }

    private func runSearch() {
        let query = searchQuery
        let mode: RemoteSearchMode = searchModeIndex == 0 ? .filename : .content
        searchRunning = true
        searchError = nil
        Task {
            do {
                let result = try await service.searchRemote(query: query, mode: mode)
                await MainActor.run {
                    searchHits = result.hits
                    searchTruncated = result.truncated
                    searchRunning = false
                    searchDone = true
                }
            } catch {
                await MainActor.run {
                    searchError = error.localizedDescription
                    searchRunning = false
                    searchDone = true
                }
            }
        }
    }

    /// 点开结果：先定位到所在目录，再打开文件；
    /// 内容命中带行号时编辑器滚动到该行。目录命中直接进入。
    private func openSearchHit(_ hit: RemoteSearchHit) {
        showSearch = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            Task {
                let meta = await service.remoteMeta(atPath: hit.path)
                if meta?.isDirectory == true {
                    await service.navigate(to: hit.path)
                    return
                }
                let parent = (hit.path as NSString).deletingLastPathComponent
                if !parent.isEmpty, parent != service.currentPath {
                    await service.navigate(to: parent)
                }
                let file = meta ?? RemoteFile(name: hit.name, path: hit.path,
                                              isDirectory: false, size: 0,
                                              permissions: nil, modifiedAt: nil)
                await MainActor.run {
                    if hit.line != nil || isTextFile(file.name) {
                        edit(file, focusLine: hit.line)
                    } else {
                        preview(file)
                    }
                }
            }
        }
    }

    // MARK: - 收藏 / 批量 / 传输状态

    private var favorites: [String] {
        guard let hostID else { return [] }
        return state.sftpFavorites[hostID.uuidString] ?? []
    }

    private var isCurrentFavorite: Bool {
        favorites.contains(service.currentPath)
    }

    private func toggleFavoriteCurrent() {
        guard let hostID else { return }
        let key = hostID.uuidString
        var list = state.sftpFavorites[key] ?? []
        if let idx = list.firstIndex(of: service.currentPath) {
            list.remove(at: idx)
        } else {
            list.append(service.currentPath)
        }
        state.sftpFavorites[key] = list
        state.save()
    }

    private func downloadSelected() {
        var byPath: [String: RemoteFile] = [:]
        for file in service.files { byPath[file.path] = file }
        for children in treeChildren.values {
            for file in children { byPath[file.path] = file }
        }
        let targets = selectedPaths.compactMap { byPath[$0] }
            .filter { !$0.isDirectory }
        selectMode = false
        selectedPaths = []
        Task {
            let urls = await service.downloadBatch(files: targets, policy: conflictPolicy)
            await MainActor.run {
                // 多文件全部进分享面板，不只分享第一个。
                if urls.count == 1 {
                    shareURL = urls.first
                } else if !urls.isEmpty {
                    shareURLs = urls
                }
            }
        }
    }

    private func transferStatusText(_ item: TransferItem) -> String {
        switch item.state {
        case "queued": return lm.t("sftp.transfer.queued")
        case "paused": return lm.t("sftp.transfer.paused")
        case "cancelled": return lm.t("sftp.transfer.cancelled")
        case "failed": return lm.t("sftp.transfer.failed")
        case "done": return lm.t("sftp.transfer.done")
        default: return String(format: "%.0f%%", item.progress * 100)
        }
    }

    private func iconFor(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp": return "photo"
        case "zip", "tar", "gz", "xz", "7z": return "archivebox"
        case "log": return "doc.text.magnifyingglass"
        case "sh": return "terminal"
        default: return "doc"
        }
    }

    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

extension URL: Identifiable {
    public var id: String { absoluteString }
}

extension View {
    /// 拖出（iOS 16+ 门控；低版本不挂载，退化为长按菜单下载）。
    @ViewBuilder
    func sftpDragOut(enabled: Bool,
                     provider: @escaping () -> NSItemProvider) -> some View {
        if enabled, #available(iOS 16.0, *) {
            self.onDrag(provider)
        } else {
            self
        }
    }

    /// 拖入（iOS 16+ 门控；低版本不挂载，退化为菜单上传）。
    @ViewBuilder
    func sftpDropIn(enabled: Bool, isTargeted: Binding<Bool>? = nil,
                    perform: @escaping ([NSItemProvider]) -> Bool) -> some View {
        if enabled, #available(iOS 16.0, *) {
            self.onDrop(of: [UTType.data.identifier, UTType.fileURL.identifier],
                        isTargeted: isTargeted, perform: perform)
        } else {
            self
        }
    }
}
