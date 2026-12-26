import AppKit
import Darwin
import IsleCore
import UniformTypeIdentifiers

/// User-chosen, standalone files. Reports, clippings and writing output share the same
/// protected directories and never replace a file selected in the save panel.
enum MarkdownExport {
    case clippings, report

    private enum Config {
        static let suffix = "md"
        static let invalid = Problem("导出文件名、格式或内容无效。")
        static let protected = Problem("请保存在纸屿知识库和本机数据目录之外。")
        static let occupied = Problem("同名文件已存在，请更换文件名。")
        static let failed = Problem("无法保存导出文件，请检查目录权限和剩余空间。")
        static let message = "另存为独立 Markdown 文件。请选择尚未使用的文件名。"
        static let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let permissions = mode_t(S_IRUSR | S_IWUSR)
    }

    private var limit: Int {
        switch self {
        case .clippings: return ClippingPolicy.maxFileBytes
        case .report: return Policy.maxRecord
        }
    }

    static func filename(_ stem: String) -> String {
        stem + ImportScan.Limits.dot + Config.suffix
    }

    @MainActor static func destination(named filename: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.canCreateDirectories = true
        panel.message = Config.message
        if let type = UTType(filenameExtension: Config.suffix) { panel.allowedContentTypes = [type] }
        return panel.runModal() == .OK ? panel.url : nil
    }

    func write(_ contents: String, to destination: URL, excluding protected: [URL]) throws {
        guard contents.utf8.count <= limit, !contents.clean.isEmpty else { throw Config.invalid }
        try Self.create(Data(contents.utf8), suffix: Config.suffix, to: destination, excluding: protected)
    }

    static func write(_ data: Data, as type: UTType, to destination: URL, excluding protected: [URL]) throws {
        guard (type == .html || type == .pdf || type == .png), let suffix = type.preferredFilenameExtension,
              !data.isEmpty, data.count <= Policy.maxBatchBytes else { throw Config.invalid }
        try create(data, suffix: suffix, to: destination, excluding: protected)
    }

    private static func create(_ data: Data, suffix: String, to destination: URL, excluding protected: [URL]) throws {
        typealias Limits = ImportScan.Limits
        let name = destination.lastPathComponent
        guard destination.isFileURL, destination.baseURL == nil,
              destination.host?.isEmpty != false || destination.host == Limits.allowedHost,
              destination.user == nil, destination.password == nil, destination.port == nil,
              destination.query == nil, destination.fragment == nil, !destination.hasDirectoryPath,
              destination.path.hasPrefix(Limits.root), destination.path.utf8.count < Int(PATH_MAX),
              destination.path.rangeOfCharacter(from: .controlCharacters) == nil,
              !destination.pathComponents.contains(Limits.dot), !destination.pathComponents.contains(Limits.parent),
              !name.hasPrefix(Limits.dot), name.utf8.count <= Int(NAME_MAX),
              !destination.deletingPathExtension().lastPathComponent.clean.isEmpty,
              destination.pathExtension.lowercased() == suffix else { throw Config.invalid }
        let parent = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        // Foundation presents /private/var as /var, a system alias rejected by O_NOFOLLOW_ANY.
        let alias = parent.pathComponents.dropFirst().first.map(Limits.privateAliases.contains) ?? false
        let path = alias ? Limits.root + Limits.privateRoot + parent.path : parent.path
        let directory = open(path, Limits.directory)
        guard directory >= 0 else { throw Config.failed }
        defer { close(directory) }
        let manager = FileManager.default
        for root in protected {
            let folder = root.standardizedFileURL.resolvingSymlinksInPath()
            guard folder.isFileURL, parent.path != folder.path,
                  !parent.path.hasPrefix(folder.path + Limits.root) else { throw Config.protected }
            if manager.fileExists(atPath: folder.path) {
                var relation = FileManager.URLRelationship.other
                try manager.getRelationship(&relation, ofDirectoryAt: folder, toItemAt: parent)
                guard relation == .other else { throw Config.protected }
            }
        }
        try Task.checkCancellation()
        var current = stat(), pinned = stat()
        func sameDirectory() -> Bool {
            lstat(path, &current) == 0 && pinned.st_ino == current.st_ino && pinned.st_dev == current.st_dev
        }
        guard fstat(directory, &pinned) == 0, sameDirectory() else { throw Config.failed }
        let temporary = Limits.dot + UUID().uuidString
        let fd = openat(directory, temporary, Config.create, Config.permissions)
        guard fd >= 0 else { throw Config.failed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        func ownsTemporary() -> Bool {
            var opened = stat(), named = stat()
            return fstat(fd, &opened) == 0 && fstatat(directory, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
                opened.st_ino == named.st_ino && opened.st_dev == named.st_dev && named.st_nlink == 1
        }
        var committed = false
        defer {
            if !committed && ownsTemporary() { unlinkat(directory, temporary, 0) }
            close(fd)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard sameDirectory(), ownsTemporary() else { throw Config.failed }
        guard renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Config.occupied : Config.failed
        }
        committed = true
    }
}
