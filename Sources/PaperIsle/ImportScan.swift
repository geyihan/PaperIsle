import Darwin
import Foundation
import IsleCore
import IsleStorage
import OSLog

/// A preview contains names, relative paths and sizes. It never retains the extracted text.
/// LibraryStore validates the selected files again under the destination library's write lock.
enum ImportScan {
    enum Limits {
        static let visited = 10_000
        static let inspectedBytes = Policy.maxBatchBytes * 4
        static let skipExamples = 40
        static let directory = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        static let root = "/"
        static let privateAliases: Set<String> = ["tmp", "var", "etc"]
        static let privateRoot = "private"
        static let dot = "."
        static let parent = ".."
        static let packages: Set<String> = ["app", "bundle", "framework", "pages", "key", "numbers", "photoslibrary", "rtfd"]
        static let allowedHost = "localhost"
        static let positionChanged = "保存位置已变化，请重新选择。"
    }

    enum Skip: String, CaseIterable, Sendable {
        case hidden = "隐藏项目"
        case linked = "链接或替身"
        case managed = "纸屿知识库"
        case package = "应用或文件包"
        case unsupported = "不支持的格式"
        case invalid = "无效资料"
        case unreadable = "无法访问"
        case duplicate = "重复选择"
        case depth = "路径超过系统长度限制"
    }

    struct Candidate: Identifiable, Sendable {
        let file: ImportFile
        let bytes: Int
        var id: URL { file.url }
        var path: String { (file.folders + [file.url.lastPathComponent]).joined(separator: Limits.root) }
    }

    struct Summary: Sendable {
        fileprivate(set) var files: [Candidate] = []
        fileprivate(set) var skips: [Skip: Int] = [:]
        fileprivate(set) var examples: [String] = []
        var skipped: Int { skips.values.reduce(0, +) }
        var hasHierarchy: Bool { files.contains { !$0.file.folders.isEmpty } }

        fileprivate mutating func skip(_ reason: Skip, _ url: URL, detail: String? = nil) {
            skips[reason, default: 0] += 1
            guard examples.count < Limits.skipExamples else { return }
            examples.append(url.lastPathComponent + " · " + (detail ?? reason.rawValue))
        }
    }

    static func scan(_ roots: [URL]) throws -> Summary {
        guard !roots.isEmpty, roots.count <= Policy.maxBatchFiles else {
            throw Problem("一次可选择 1 至 \(Policy.maxBatchFiles) 个文件或文件夹。")
        }
        let trace = UUID().uuidString
        Policy.logger.info("Import preview started \(trace, privacy: .public), roots \(roots.count)")
        var scanner = Scanner()
        do {
            let urls = try roots.map(checkedURL).sorted { $0.pathComponents.count < $1.pathComponents.count }
            for url in urls { try scanner.start(url) }
            var result = scanner.summary
            result.files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            Policy.logger.info("Import preview complete \(trace, privacy: .public), files \(result.files.count), skipped \(result.skipped)")
            return result
        } catch {
            Policy.logger.error("Import preview stopped \(trace, privacy: .public)")
            throw error
        }
    }

    static func hierarchyIssue(_ files: [Candidate], in library: Library, parent: UUID?) -> String? {
        if let parent {
            var byID = [UUID: LibraryFolder]()
            for folder in library.folders {
                guard byID.updateValue(folder, forKey: folder.id) == nil else { return Limits.positionChanged }
            }
            var seen = Set<UUID>()
            var cursor: UUID? = parent
            while let id = cursor {
                guard seen.insert(id).inserted, let folder = byID[id] else { return Limits.positionChanged }
                cursor = folder.parentID
            }
        }
        var checked = Set<String>()
        for item in files {
            for name in item.file.folders where checked.insert(name).inserted {
                if (try? Organization.folderName(name)) == nil {
                    return "含无效的文件夹名称。可关闭“保留文件夹层级”或取消选择相关资料。"
                }
            }
        }
        return nil
    }

    private static func checkedURL(_ url: URL) throws -> URL {
        let path = url.path
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == Limits.allowedHost,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              path.hasPrefix(Limits.root), path != Limits.root, !path.contains(Limits.root + Limits.root),
              path.utf8.count < Int(PATH_MAX),
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              !url.pathComponents.contains(Limits.dot), !url.pathComponents.contains(Limits.parent)
        else { throw Problem("请选择有效的本地资料路径。") }
        // Keep the same macOS system aliases as LibraryFiles.readImport. Do not resolve user links.
        let first = url.pathComponents.dropFirst().first
        let alias = first.map { Limits.privateAliases.contains($0) } ?? false
        let canonical = alias ? Limits.root + Limits.privateRoot + path : path
        guard canonical.utf8.count < Int(PATH_MAX) else { throw Problem("资料路径过长。") }
        return URL(fileURLWithPath: canonical, isDirectory: false)
    }

    private struct Scanner {
        var summary = Summary()
        private var seen = Set<URL>()
        private var scheduled = 0
        private var inspected = 0
        private var bytes = 0

        mutating func start(_ url: URL) throws {
            try Task.checkCancellation()
            var parent = url.deletingLastPathComponent()
            let prefixCount = parent.pathComponents.count
            while parent.path != Limits.root {
                try Task.checkCancellation()
                let fd = open(parent.path, Limits.directory)
                guard fd >= 0 else {
                    summary.skip(errno == ELOOP ? .linked : .unreadable, url)
                    return
                }
                let reason = exclusion(fd, parent)
                close(fd)
                if let reason { summary.skip(reason, url); return }
                let next = parent.deletingLastPathComponent()
                guard next.path != parent.path else { summary.skip(.unreadable, url); return }
                parent = next
            }
            var pending = [URL]()
            try enqueue(url, in: &pending)
            while let next = pending.popLast() {
                try Task.checkCancellation()
                try visit(next, prefixCount: prefixCount, pending: &pending)
            }
        }

        // Charge the budget before queueing so one wide directory cannot grow the stack without bound.
        private mutating func enqueue(_ url: URL, in pending: inout [URL]) throws {
            guard scheduled < Limits.visited else {
                throw Problem("目录内容超过 \(Limits.visited) 项，请选取较小的子目录。")
            }
            scheduled += 1
            pending.append(url)
        }

        private func exclusion(_ fd: Int32, _ url: URL) -> Skip? {
            switch LibraryLocation.marker(in: fd) {
            case .present: return .managed
            case .unreadable: return .unreadable
            case .absent: break
            }
            if Limits.packages.contains(url.pathExtension.lowercased()) { return .package }
            guard let flags = try? url.resourceValues(forKeys: [.isPackageKey]) else { return .unreadable }
            return flags.isPackage == true ? .package : nil
        }

        private mutating func visit(_ url: URL, prefixCount: Int, pending: inout [URL]) throws {
            guard seen.insert(url).inserted else { summary.skip(.duplicate, url); return }
            guard !url.lastPathComponent.hasPrefix(Limits.dot) else { summary.skip(.hidden, url); return }
            var info = stat()
            guard url.path.utf8.count < Int(PATH_MAX) else { summary.skip(.depth, url); return }
            guard lstat(url.path, &info) == 0 else {
                summary.skip(.unreadable, url); return
            }
            guard info.st_flags & UInt32(UF_HIDDEN) == 0 else { summary.skip(.hidden, url); return }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                summary.skip(.linked, url)
            case S_IFDIR:
                try enqueueChildren(of: url, in: &pending)
            case S_IFREG:
                guard Policy.extensions.contains(url.pathExtension.lowercased()) else { summary.skip(.unsupported, url); return }
                if (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true {
                    summary.skip(.linked, url); return
                }
                let folders = Array(url.pathComponents.dropFirst(prefixCount).dropLast())
                try inspect(url, folders: folders, size: info.st_size)
            default:
                summary.skip(.unsupported, url)
            }
        }

        // Close this directory before starting another one, including on cancellation and errors.
        private mutating func enqueueChildren(of url: URL, in pending: inout [URL]) throws {
            let fd = open(url.path, Limits.directory)
            guard fd >= 0 else { summary.skip(.unreadable, url); return }
            if let reason = exclusion(fd, url) {
                close(fd)
                summary.skip(reason, url)
                return
            }
            guard let stream = fdopendir(fd) else {
                close(fd)
                summary.skip(.unreadable, url)
                return
            }
            defer { closedir(stream) }
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let item = readdir(stream) else {
                    if errno != 0 { throw Problem("读取文件夹时发生错误，请检查目录权限。") }
                    break
                }
                let count = Int(item.pointee.d_namlen)
                let name = withUnsafeBytes(of: &item.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
                guard let name else { throw Problem("文件夹中存在无法识别的文件名。") }
                guard name != Limits.dot, name != Limits.parent else { continue }
                try enqueue(url.appending(path: name, directoryHint: .notDirectory), in: &pending)
            }
        }

        private mutating func inspect(_ url: URL, folders: [String], size: Int64) throws {
            inspected += 1
            guard inspected <= Policy.maxBatchFiles else {
                throw Problem("候选文件超过 \(Policy.maxBatchFiles) 份，请按子目录分批导入。")
            }
            let limit = AttachmentFormat.byteLimit(ext: url.pathExtension)
            guard size > 0, size <= limit else {
                summary.skip(.invalid, url, detail: "文件为空或超过单份容量上限")
                return
            }
            bytes += Int(size)
            guard bytes <= Limits.inspectedBytes else {
                throw Problem("预检资料超过 \(ByteCountFormatter.string(fromByteCount: Int64(Limits.inspectedBytes), countStyle: .binary))，请选取较小范围。")
            }
            do {
                let count = try autoreleasepool { try LibraryStore.inspectImport(url) }
                summary.files.append(Candidate(file: ImportFile(url: url, folders: folders), bytes: count))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summary.skip(.invalid, url, detail: error.localizedDescription)
            }
        }
    }
}
