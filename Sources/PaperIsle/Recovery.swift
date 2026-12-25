import SwiftUI
import IsleCore
import IsleStorage

struct RecoveryCopy: Identifiable, Sendable {
    let id: UUID
    let title: String
    let key: EntryKey
    let date: Date
    let url: URL

    let info: RecoveryInfo

    static func makeDestination(at root: URL = Desktop.backups) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard directory.isDirectory == true, directory.isSymbolicLink != true else { throw Problem("恢复目录不可用。") }
        return root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }

    static func list(at root: URL = Desktop.backups) throws -> [Self] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        let props: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey]
        guard try root.resourceValues(forKeys: props).isSymbolicLink != true else { throw Problem("恢复目录不能为符号链接。") }
        var copies = [Self]()
        let candidates = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(props), options: .skipsHiddenFiles)
        for url in candidates {
            guard let id = UUID(uuidString: url.lastPathComponent),
                  let attr = try? url.resourceValues(forKeys: props), attr.isDirectory == true,
                  attr.isSymbolicLink != true, let date = attr.creationDate else { continue }
            guard let info = try? LibraryStore.recoveryInfo(at: url) else { continue }
            let key = EntryKey(library: info.libraryID, document: info.itemID)
            copies.append(.init(id: id, title: info.title, key: key, date: date, url: url, info: info))
        }
        return copies.sorted { $0.date > $1.date }
    }
}

struct RecoverySheet: View {
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var records = [RecoveryCopy]()
    @UIState private var error = ""
    @UIState private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("回收站").font(.title2.weight(.semibold))
                Spacer()
                Button("恢复整个知识库…") { model.panel = .backup(nil) }.disabled(model.inProgress)
            }
            Text("副本仅保存在这台 Mac 上。恢复到原目录，原上级已移除时放回库根目录。恢复后仍保留副本，不会覆盖已有内容。")
                .foregroundStyle(.secondary)
            Divider()
            if loading { ProgressView() }
            if !loading && records.isEmpty {
                BlankState(symbol: "trash", title: "暂无副本", detail: "移除的文件夹和文档可在这里恢复。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(records) { item in
                            let shelf = model.shelves.first { $0.id == item.key.library }
                            let exists = item.info.isFolder
                                ? model.indexes[item.key.library]?.byID[item.info.itemID] != nil
                                : shelf?.library.documents.contains(where: { $0.id == item.key.document }) == true
                            HStack {
                                Image(systemName: item.info.isFolder ? "folder" : "doc.text").foregroundStyle(Ink.accent)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(item.title).font(.headline).lineLimit(1)
                                        if item.info.isFolder {
                                            Text("\(item.info.folderCount) 个文件夹 · \(item.info.documentCount) 篇").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Text((shelf?.displayName ?? "原库未挂载") + " · " +
                                         item.date.formatted(date: .numeric, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                IconButton("folder", "在访达中显示副本") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                                Button(exists ? "已在库中" : "恢复") {
                                    Task {
                                        do { try await model.restore(item); dismiss() }
                                        catch { self.error = error.localizedDescription }
                                    }
                                }.disabled(exists || shelf?.mode.writable != true)
                            }
                        }
                    }.padding(.trailing, 6)
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                if model.inProgress { ProgressView().controlSize(.small) }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: Desktop.sheetWidth, height: 400)
        .disabled(model.inProgress)
        .task {
            defer { loading = false }
            do { records = try await Task.detached { try RecoveryCopy.list() }.value }
            catch { self.error = error.localizedDescription }
        }
    }
}
