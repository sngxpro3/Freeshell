import SwiftUI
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
    @State private var editTarget: RemoteFile?
    @State private var editText = ""
    @State private var previewText: String?
    @State private var previewTitle = ""
    @State private var quickLookURL: URL?
    @State private var selectMode = false
    @State private var selectedPaths: Set<String> = []
    @State private var deleteTarget: RemoteFile?
    @State private var editMeta: RemoteFile?
    @State private var editConflict = false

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
                Button(action: { Task { await service.reload() } }) {
                    Image(systemName: "arrow.clockwise")
                }
                Menu {
                    Button(action: { showNewFolder = true }) {
                        Label(lm.t("sftp.newfolder"), systemImage: "folder.badge.plus")
                    }
                    Button(action: { showUploadPicker = true }) {
                        Label(lm.t("sftp.upload"), systemImage: "arrow.up.doc")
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
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.secondary.opacity(0.08))

            if !service.transfers.isEmpty {
                VStack(spacing: 4) {
                    ForEach(service.transfers.prefix(4)) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.isUpload ? "arrow.up.circle" : "arrow.down.circle")
                            Text(item.name).font(.caption).lineLimit(1)
                            ProgressView(value: item.progress)
                            Text(transferStatusText(item))
                                .font(.caption2).foregroundColor(.secondary)
                            if item.state == "running" {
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

            List {
                ForEach(service.files) { file in
                    fileRow(file)
                }
            }
            .listStyle(PlainListStyle())

            if let error = service.errorText {
                Text(error).font(.caption).foregroundColor(.red)
                    .padding(8)
            }
        }
        .sheet(isPresented: $showUploadPicker) {
            MultiDocumentPicker { urls in
                showUploadPicker = false
                Task { await service.uploadBatch(localURLs: urls) }
            }
        }
        .sheet(item: $quickLookURL) { url in
            QuickLookPreview(url: url)
        }
        .alert(item: $deleteTarget) { file in
            Alert(title: Text(lm.t("common.danger.confirm.title")),
                  message: Text(lm.tf("sftp.delete.confirm", file.name)),
                  primaryButton: .destructive(Text(lm.t("common.delete"))) {
                      Task { await service.delete(file: file) }
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
        }
        .sheet(item: $shareURL) { url in
            ShareSheet(items: [url])
        }
        .sheet(item: $editTarget) { file in
            NavigationView {
                TextEditor(text: $editText)
                    .font(.system(.body, design: .monospaced))
                    .navigationBarTitle(file.name, displayMode: .inline)
                    .navigationBarItems(
                        leading: Button(lm.t("common.cancel")) { editTarget = nil },
                        trailing: Button(lm.t("common.save")) {
                            saveEdit(file: file, force: false)
                        })
            }
        }
        .alert(isPresented: $editConflict) {
            Alert(title: Text(lm.t("sftp.edit.conflict.title")),
                  message: Text(lm.t("sftp.edit.conflict")),
                  primaryButton: .destructive(Text(lm.t("sftp.edit.force"))) {
                      if let file = editTarget { saveEdit(file: file, force: true) }
                  },
                  secondaryButton: .cancel(Text(lm.t("common.cancel"))))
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
        .sheet(isPresented: Binding(get: { previewText != nil },
                                     set: { if !$0 { previewText = nil } })) {
            NavigationView {
                ScrollView {
                    Text(previewText ?? "")
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationBarTitle(previewTitle, displayMode: .inline)
            }
        }
    }

    private func fileRow(_ file: RemoteFile) -> some View {
        HStack(spacing: 10) {
            if selectMode, !file.isDirectory {
                Image(systemName: selectedPaths.contains(file.path)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(.accentColor)
            }
            Image(systemName: file.isDirectory ? "folder.fill" : iconFor(file.name))
                .foregroundColor(file.isDirectory ? .accentColor : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(1)
                Text(file.isDirectory ? lm.t("sftp.folder")
                     : "\(FreeshellFormat.bytes(file.size))\(file.modifiedAt.map { " · " + dateText($0) } ?? "")")
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if let permissions = file.permissions {
                Text(String(format: "%o", permissions & 0o777))
                    .font(.caption2).foregroundColor(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if selectMode, !file.isDirectory {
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
            if !file.isDirectory {
                Button(action: {
                    Task {
                        if let url = await service.download(file: file) {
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
            Button(action: { deleteTarget = file }) {
                Label(lm.t("common.delete"), systemImage: "trash")
            }
        }
    }

    private func preview(_ file: RemoteFile) {
        let ext = (file.name as NSString).pathExtension.lowercased()
        let textExts = ["txt", "log", "md", "json", "yml", "yaml", "toml", "ini", "conf",
                        "sh", "py", "js", "ts", "swift", "c", "h", "cpp", "go", "rs", "xml", "html", "css"]
        if textExts.contains(ext) || file.size < 256 * 1024 {
            Task {
                if let text = try? await service.readText(file: file) {
                    await MainActor.run {
                        previewTitle = file.name
                        previewText = text
                    }
                }
            }
        } else {
            // 图片/PDF/其他文档：下载后 QuickLook 预览。
            Task {
                if let url = await service.download(file: file) {
                    await MainActor.run { quickLookURL = url }
                }
            }
        }
    }

    private func edit(_ file: RemoteFile) {
        Task {
            if let result = try? await service.readTextWithMeta(file: file) {
                await MainActor.run {
                    editText = result.text
                    editMeta = result.meta
                    editTarget = file
                }
            }
        }
    }

    private func saveEdit(file: RemoteFile, force: Bool) {
        Task {
            do {
                try await service.writeText(file: file, text: editText,
                                            openedMeta: editMeta, force: force)
                await MainActor.run { editTarget = nil }
            } catch {
                await MainActor.run { editConflict = true }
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
        let targets = service.files.filter { selectedPaths.contains($0.path) }
        selectMode = false
        selectedPaths = []
        Task {
            let urls = await service.downloadBatch(files: targets)
            if let first = urls.first {
                await MainActor.run { shareURL = first }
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
