import SwiftUI
import FreeshellKit

struct SFTPView: View {
    @EnvironmentObject var lm: LanguageManager
    @ObservedObject var service: SFTPService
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
                } label: {
                    Image(systemName: "plus")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.secondary.opacity(0.08))

            if !service.transfers.isEmpty {
                VStack(spacing: 4) {
                    ForEach(service.transfers.prefix(3)) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.isUpload ? "arrow.up.circle" : "arrow.down.circle")
                            Text(item.name).font(.caption).lineLimit(1)
                            ProgressView(value: item.progress)
                            Text(item.failed ? lm.t("sftp.transfer.failed")
                                 : item.finished ? lm.t("sftp.transfer.done")
                                 : String(format: "%.0f%%", item.progress * 100))
                                .font(.caption2).foregroundColor(.secondary)
                        }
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
            DocumentPicker { url in
                showUploadPicker = false
                Task { await service.upload(localURL: url) }
            }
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
                            Task { await service.writeText(file: file, text: editText) }
                            editTarget = nil
                        })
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
            if file.isDirectory {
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
            Button(action: {
                Task { await service.delete(file: file) }
            }) { Label(lm.t("common.delete"), systemImage: "trash") }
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
            Task {
                if let url = await service.download(file: file) {
                    await MainActor.run { shareURL = url }
                }
            }
        }
    }

    private func edit(_ file: RemoteFile) {
        Task {
            if let text = try? await service.readText(file: file) {
                await MainActor.run {
                    editText = text
                    editTarget = file
                }
            }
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
