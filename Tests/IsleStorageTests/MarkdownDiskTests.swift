import Darwin
import Foundation
import IsleCore
@testable import IsleStorage
import Testing

@Suite("Markdown 磁盘读取边界")
struct MarkdownDiskTests {
    private enum Sample {
        static let header = Data("{}".utf8)
        static let text = Data("示例正文".utf8)
        static let anchor = Data(UUID().uuidString.utf8)
        static let wiki = LibraryFormat.wiki
        static let folder = wiki + "/Go"
        static let empty = folder + "/Empty"
        static let article = folder + "/Note.md"
        static let outside = wiki + "/Other.md"
        static let marker = folder + "/" + MarkdownPolicy.anchor
        static let metadata = MarkdownPolicy.record(UUID())
        static let attachment = Policy.originals + "/" + LibraryFormat.sha(text) + ".txt"
        static let assets = wiki + "/Pictures" + WikiLayout.assets
        static let date = Date(timeIntervalSince1970: 1_700_000_000)
        static let extra = Data(repeating: .zero, count: Policy.maxRecord + 1)
    }

    private func fixture(_ body: (URL, MarkdownDisk) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        for path in [Sample.empty, Policy.originals] {
            try manager.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        try Sample.header.write(to: root.appending(path: Policy.manifest))
        try Sample.anchor.write(to: root.appending(path: Sample.marker))
        try Sample.text.write(to: root.appending(path: Sample.article))
        try LibraryFiles.inspectRoot(root) { fd in
            try #require(flock(fd, LOCK_SH | LOCK_NB) == .zero)
            defer { _ = flock(fd, LOCK_UN) }
            try body(root, MarkdownDisk(root: root, fd: fd))
            var info = stat()
            #expect(fstat(fd, &info) == .zero)
        }
    }

    @Test("只收录正文、锚点和受管元数据，目录身份不随子文件变化")
    func inventoryAndIdentity() throws {
        try fixture { root, disk in
            let manager = FileManager.default
            let first = try disk.inventory()
            #expect(Set(first.folders.keys) == [MarkdownPolicy.root, Sample.wiki, Sample.folder, Sample.empty])
            #expect(Set(first.folders.values).count == first.folders.count)
            for directory in [MarkdownPolicy.metadata, Sample.assets] {
                try manager.createDirectory(at: root.appending(path: directory), withIntermediateDirectories: false)
            }
            for path in [Sample.assets + "/Ignored.md", Sample.folder + "/Other.txt", Sample.wiki + "/.gitignore", Sample.metadata,
                         Sample.attachment, MarkdownPolicy.metadata + "/" + MarkdownDisk.Rule.finder] {
                try Sample.text.write(to: root.appending(path: path))
            }
            try manager.setAttributes([.modificationDate: Sample.date], ofItemAtPath: root.appending(path: Sample.article).path)
            let next = try disk.inventory()
            #expect(next.folders == first.folders)
            #expect(next.modified == [Sample.article: Sample.date])
            #expect(next.files == [Policy.manifest: Sample.header, Sample.article: Sample.text,
                                   Sample.marker: Sample.anchor, Sample.metadata: Sample.text])
            #expect(try disk.read(Sample.attachment, limit: Sample.text.count) == Sample.text)
            #expect(throws: Problem.self) { try disk.read(Sample.attachment, limit: Sample.text.count - 1) }
            let original = root.appending(path: Sample.empty)
            try manager.moveItem(at: original, to: root.appending(path: Sample.folder + "/Moved"))
            try manager.createDirectory(at: original, withIntermediateDirectories: false)
            let replaced = try disk.inventory()
            #expect(replaced.folders[Sample.empty] != first.folders[Sample.empty])
            #expect(replaced.folders[Sample.folder + "/Moved"] == first.folders[Sample.empty])
        }
    }

    @Test("范围先于内容读取，锚点复核不读取正文或元数据")
    func scopeBeforeRead() throws {
        try fixture { root, disk in
            try FileManager.default.createDirectory(at: root.appending(path: MarkdownPolicy.metadata),
                                                    withIntermediateDirectories: false)
            try Sample.extra.write(to: root.appending(path: Sample.outside))
            try Sample.extra.write(to: root.appending(path: Sample.metadata))
            let identity = try disk.inventory(anchorsOnly: true)
            #expect(identity.files == [Policy.manifest: Sample.header, Sample.marker: Sample.anchor])
            #expect(identity.modified.isEmpty)
            #expect(throws: Problem.self) { try disk.inventory(allowedFolders: [Sample.folder]) }
            try Sample.header.write(to: root.appending(path: Sample.metadata))
            let restricted = try disk.inventory(allowedFolders: [Sample.folder])
            #expect(restricted.folders == identity.folders)
            #expect(restricted.files[Sample.metadata] == Sample.header)
            #expect(restricted.files[Sample.marker] == Sample.anchor)
            #expect(restricted.files[Sample.article] == Sample.text)
            #expect(restricted.files[Sample.outside] == nil)
            #expect(Set(restricted.modified.keys) == [Sample.article])
            let denied = try disk.inventory(allowedFolders: [])
            #expect(denied.modified.isEmpty)
            #expect(denied.files[Sample.article] == nil)
            #expect(throws: Problem.self) { try disk.inventory() }
        }
    }

    @Test("拒绝越界、组合字符掩盖的路径分隔、非受管文件和超限参数")
    func invalidArguments() throws {
        try fixture { root, disk in
            let ignored = Sample.wiki + "/Other.txt"
            let unknown = Policy.originals + "/Other.txt"
            for path in [ignored, unknown] { try Sample.text.write(to: root.appending(path: path)) }
            for path in ["", root.path, ignored, unknown, "Wiki//Go/Note.md", "Wiki/./Go/Note.md",
                         "Wiki/Go/../Go/Note.md", "Wiki/Go/../\u{301}Note.md", "Wiki/Go/Note.md\u{0}",
                         "Wiki/Go\\Note.md", "Wiki/Go:Note.md", "Wiki/.hidden.md", "Wiki/Go/Note.md/"] {
                #expect(throws: Problem.self) { try disk.read(path, limit: Policy.maxRecord) }
            }
            for limit in [Int.min, .zero, Int.max] {
                #expect(throws: Problem.self) { try disk.read(Sample.article, limit: limit) }
            }
            for folder in [Sample.assets, "Wiki/../Sources", "Wiki//Go", Policy.originals] {
                #expect(throws: Problem.self) { try disk.inventory(allowedFolders: [folder]) }
            }
        }
    }

    @Test("拒绝目录链接、文件链接、硬链接及借用错误的根描述符")
    func unsafeEntries() throws {
        try fixture { root, disk in
            let manager = FileManager.default
            let alias = root.appending(path: Sample.outside)
            let article = root.appending(path: Sample.article)
            try manager.createSymbolicLink(at: alias, withDestinationURL: article)
            #expect(throws: Problem.self) { try disk.inventory() }
            #expect(throws: Problem.self) { try disk.read(Sample.outside, limit: Policy.maxRecord) }
            try manager.removeItem(at: alias)
            try manager.linkItem(at: article, to: alias)
            #expect(throws: Problem.self) { try disk.inventory() }
            #expect(throws: Problem.self) { try disk.read(Sample.article, limit: Policy.maxRecord) }
            try manager.removeItem(at: alias)
            try manager.createSymbolicLink(at: root.appending(path: Sample.assets),
                                           withDestinationURL: root.appending(path: Sample.folder))
            #expect(throws: Problem.self) { try disk.inventory() }
            _ = try LibraryFiles.inspectRoot(root.appending(path: Sample.wiki)) { wrong in
                #expect(throws: Problem.self) { try MarkdownDisk(root: root, fd: wrong).inventory() }
            }
        }
    }

    @Test("配图按需读取，拒绝伪造的名称、错误层级和链接")
    func images() throws {
        try fixture { root, disk in
            let manager = FileManager.default
            let directory = root.appending(path: Sample.assets)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            let digest = String(LibraryFormat.sha(Sample.text).prefix(WikiLayout.digestCharacters))
            let base = WikiLayout.imagePrefix + digest
            let image = base + ".png"
            let relative = Sample.assets + "/" + image
            let valid = directory.appending(path: image)
            try Sample.text.write(to: valid)
            #expect(try disk.read(relative, limit: Policy.maxBytes) == Sample.text)
            #expect(try disk.inventory().files[relative] == nil)
            let invalid = [base + ".txt", base + ".PNG", image + ".png", base + "f.png",
                           WikiLayout.imagePrefix + String(repeating: "z", count: WikiLayout.digestCharacters) + ".jpg"]
            for file in invalid {
                try Sample.text.write(to: directory.appending(path: file))
                #expect(throws: Problem.self) { try disk.read(Sample.assets + "/" + file, limit: Policy.maxBytes) }
            }
            try manager.moveItem(at: valid, to: root.appending(path: Sample.folder + "/" + image))
            #expect(throws: Problem.self) { try disk.read(Sample.folder + "/" + image, limit: Policy.maxBytes) }
            try manager.removeItem(at: directory)
            try manager.createSymbolicLink(at: directory, withDestinationURL: root.appending(path: Sample.folder))
            #expect(throws: Problem.self) { try disk.read(relative, limit: Policy.maxBytes) }
        }
    }

    @Test("过深的目录与取消的读取立即停止")
    func limits() async throws {
        try fixture { root, disk in
            let path = Array(repeating: "x", count: MarkdownDisk.Rule.depth + 1).joined(separator: "/")
            try FileManager.default.createDirectory(at: root.appending(path: Sample.wiki + "/" + path),
                                                    withIntermediateDirectories: true)
            #expect(throws: Problem.self) { try disk.inventory() }
            #expect(throws: Problem.self) { try disk.inventory(allowedFolders: [Sample.wiki + "/" + path]) }
        }
        let cancelled = Task {
            try fixture { _, disk in
                withUnsafeCurrentTask { $0?.cancel() }
                #expect(throws: CancellationError.self) { try disk.inventory() }
                #expect(throws: CancellationError.self) { try disk.read(Sample.article, limit: Policy.maxRecord) }
            }
        }
        try await cancelled.value
    }

    @Test("元数据必须是单层且名称规范，拒绝未下载占位与中断文件")
    func conflictsAndPlaceholders() throws {
        try fixture { root, disk in
            let manager = FileManager.default
            let metadata = root.appending(path: MarkdownPolicy.metadata)
            try manager.createDirectory(at: metadata, withIntermediateDirectories: false)
            for path in [MarkdownPolicy.metadata + "/unknown.json", MarkdownPolicy.metadata + "/Other.txt",
                         ".paperisle-interrupted", "Wiki/.Note.md.icloud", "Wiki/Go/.paperisle-folder 2"] {
                let url = root.appending(path: path)
                try Sample.text.write(to: url)
                #expect(throws: Problem.self) { try disk.inventory() }
                try manager.removeItem(at: url)
            }
            try manager.createDirectory(at: metadata.appending(path: "Nested"), withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try disk.inventory() }
            try manager.removeItem(at: metadata)
            for item in [Policy.manifest, Sample.wiki, Policy.originals] {
                let current = root.appending(path: item)
                let moved = root.appending(path: "Moved")
                try manager.moveItem(at: current, to: moved)
                #expect(throws: Problem.self) { try disk.inventory() }
                try manager.moveItem(at: moved, to: current)
            }
        }
    }

    @Test("云端必须明确下载完成且无冲突")
    func cloudStatus() {
        #expect(MarkdownDisk.ready(ubiquitous: false, conflict: nil, status: nil))
        #expect(MarkdownDisk.ready(ubiquitous: true, conflict: false, status: .current))
        #expect(!MarkdownDisk.ready(ubiquitous: true, conflict: nil, status: .current))
        #expect(!MarkdownDisk.ready(ubiquitous: true, conflict: true, status: .current))
        #expect(!MarkdownDisk.ready(ubiquitous: nil, conflict: false, status: nil))
        #expect(!MarkdownDisk.ready(ubiquitous: true, conflict: false, status: nil))
        #expect(!MarkdownDisk.ready(ubiquitous: true, conflict: false, status: .notDownloaded))
        #expect(!MarkdownDisk.ready(ubiquitous: true, conflict: false, status: .downloaded))
    }
}
