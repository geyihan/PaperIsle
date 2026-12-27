import Foundation
import Combine
import Darwin
import OSLog
import IsleCore

extension Clipping {
    private static let disallowed = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)

    func validate() throws {
        let bytesPerScalar = MemoryLayout<Unicode.Scalar>.size
        func name(_ text: String, _ field: String, limit: Int) throws {
            guard text.utf8.count <= limit * bytesPerScalar,
                  try text.checked(field, limit: limit) == text else { throw Problem("\(field)格式无效。") }
        }
        func body(_ text: String, _ field: String, limit: Int) throws {
            guard text.utf8.count <= limit * bytesPerScalar, text.count <= limit,
                  text.rangeOfCharacter(from: Self.disallowed) == nil else {
                throw Problem("\(field)含非法控制字符或超出长度限制（\(limit) 字）。")
            }
        }
        guard (0...ClippingPolicy.maxOffset).contains(offset), (sourceID == nil) == (sourceName == nil),
              [created, modified].allSatisfy({ (.distantPast ... Date.distantFuture).contains($0) }) else {
            throw Problem("摘录来源、位置或日期无效。")
        }
        try name(documentTitle, "文档标题", limit: Policy.maxName)
        try name(libraryName, "知识库名称", limit: ClippingPolicy.maxLibraryName)
        if let sourceName { try name(sourceName, "资料名", limit: Policy.maxFileName) }
        if let locator { try name(locator, "原文定位", limit: ClippingPolicy.maxLocator) }
        try body(quote, "摘录", limit: ClippingPolicy.maxQuote)
        guard !quote.clean.isEmpty else { throw Problem("摘录内容不能为空。") }
        try body(note, "批注", limit: ClippingPolicy.maxNote)
        if let pdfAnchor {
            guard let sourceName, (sourceName as NSString).pathExtension.lowercased() == Policy.pdfExtension,
                  (try? LibraryFormat.validateOriginal(name: sourceName, digest: pdfAnchor.digest)) != nil
            else { throw PDFTextAnchor.invalid }
            try pdfAnchor.validate(quote: quote, locator: locator)
        }
    }
}

/// Private to this Mac. All mutations commit to disk before the new list becomes observable.
@MainActor
final class ClippingStore: ObservableObject {
    @Published private(set) var items: [Clipping] = []
    @Published private(set) var issue: String?
    @Published private(set) var relocated = [UUID: Clipping]()
    let locations: ClippingLocationStore
    private let file: URL
    private var baseline: Data?

    private struct Anchor: Hashable {
        let key: EntryKey
        let source: UUID?
        let offset: Int
        let digest: String?
        let page: Int?
        let quote: String
        init(_ item: Clipping) {
            key = item.key
            source = item.sourceID
            offset = item.pdfAnchor?.offset ?? item.offset
            digest = item.pdfAnchor?.digest
            page = item.pdfAnchor?.number
            quote = item.quote
        }
    }

    private struct Archive: Codable {
        static let version = 1
        let schema: Int
        let items: [Clipping]
    }

    private static let log = Logger(subsystem: Policy.subsystem, category: "clippings")
    private static let malformed = Problem("摘录文件内容异常。已保留原文件并暂停写入。")
    private static let duplicate = Problem("这段文字已在相同位置摘录。")

    init(file: URL = Desktop.home.appending(path: ClippingPolicy.fileName)) {
        self.file = file
        locations = ClippingLocationStore(home: file.deletingLastPathComponent())
        do {
            guard let bytes = try ClippingFile.load(file) else { return }
            let archive = try JSONDecoder().decode(Archive.self, from: bytes)
            guard archive.schema == Archive.version, archive.items.count <= ClippingPolicy.maxItems,
                  Set(archive.items.map(\.id)).count == archive.items.count else { throw Self.malformed }
            var anchors = Set<Anchor>()
            for item in archive.items {
                try item.validate()
                guard anchors.insert(Anchor(item)).inserted else { throw Self.malformed }
            }
            baseline = bytes
            items = archive.items.sorted(by: Self.newestFirst)
            for item in items {
                if let current = locations.binding(item)?.current, current.method == .confirmed {
                    relocated[item.id] = current.target
                }
            }
            Self.log.info("Loaded \(self.items.count) local clippings")
        } catch {
            issue = (error as? Problem ?? Self.malformed).message
            Self.log.error("Clippings unavailable. Writes disabled")
        }
    }

    private static func newestFirst(_ a: Clipping, _ b: Clipping) -> Bool {
        a.created == b.created ? a.id.uuidString < b.id.uuidString : a.created > b.created
    }

    func matching(_ item: Clipping) -> Clipping? {
        let anchor = Anchor(item)
        return items.first { Anchor($0) == anchor }
    }

    /// The editor holds the original value, not just an ID. Never recreate
    /// a deleted clipping or overwrite a newer edit from another window.
    func updateNote(_ note: String, replacing original: Clipping) throws {
        guard let current = items.first(where: { $0.id == original.id }),
              current == original, current.note.utf8.elementsEqual(original.note.utf8),
              current.quote.utf8.elementsEqual(original.quote.utf8) else {
            throw Problem("这条摘录已改变或移除，未保存批注。请保留输入并重新核对。")
        }
        var updated = current
        updated.note = note
        try save(updated)
    }

    func save(_ item: Clipping) throws {
        if let issue { throw Problem(issue) }
        try item.validate()
        var next = items
        if let index = next.firstIndex(where: { $0.id == item.id }) {
            next[index].note = item.note
            guard next[index] == item else { throw Problem("仅可修改批注，不能替换原摘录。") }
        } else {
            guard matching(item) == nil else { throw Self.duplicate }
            guard next.count < ClippingPolicy.maxItems else {
                throw Problem("本机最多保存 \(ClippingPolicy.maxItems) 条摘录。")
            }
            next.insert(item, at: next.firstIndex { Self.newestFirst(item, $0) } ?? next.endIndex)
        }
        try commit(next)
    }

    func target(_ item: Clipping) -> Clipping { relocated[item.id] ?? item }

    func relocate(_ item: Clipping, to location: ClippingLocation?, expected: ClippingBinding?) throws {
        guard issue == nil, items.contains(item) else { throw LocationPolicy.stale }
        let archive = try LocalArchiveFile<LocationPolicy>(home: file.deletingLastPathComponent())
        try archive.exclusively {
            guard try ClippingFile.load(file) == baseline else { throw LocationPolicy.stale }
            if let location {
                try locations.set(location, for: item, expected: expected, live: items, locked: archive)
            } else if let expected {
                try locations.undo(item, expected: expected, live: items, locked: archive)
            } else { throw LocationPolicy.stale }
        }
        let next = locations.binding(item)?.current
        relocated[item.id] = next?.method == .confirmed ? next?.target : nil
    }

    func remove(_ id: UUID, expected: Clipping? = nil) throws {
        if let issue { throw Problem(issue) }
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw Problem("摘录已不存在。") }
        if let expected {
            guard items[index] == expected, items[index].note.utf8.elementsEqual(expected.note.utf8) else {
                throw LocationPolicy.stale
            }
        }
        var next = items
        next.remove(at: index)
        try commit(next, removing: id)
        relocated[id] = nil
    }

    private func commit(_ next: [Clipping], removing id: UUID? = nil) throws {
        let trace = UUID().uuidString
        Self.log.info("Clippings commit started \(trace, privacy: .public)")
        do {
            let bytes = try JSONEncoder().encode(Archive(schema: Archive.version, items: next))
            guard bytes.count <= ClippingPolicy.maxFileBytes else { throw Problem("本机摘录文件已达到容量上限。") }
            try ClippingFile.publish(bytes, to: file, replacing: baseline) { directory, publish in
                if let id {
                    try locations.removeLocked(id, directory: directory, publish: publish)
                } else {
                    try publish()
                }
            }
            baseline = bytes
            items = next
            Self.log.info("Clippings commit complete \(trace, privacy: .public)")
        } catch {
            Self.log.error("Clippings commit failed \(trace, privacy: .public)")
            throw error as? Problem ?? Problem("无法保存摘录，请检查本机目录权限与可用空间。")
        }
    }
}

/// Lock the directory, because every successful save replaces the file's inode.
private enum ClippingFile {
    private static let directory = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    private static let readOnly = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    private static let create = O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL
    private static let privateFile = mode_t(S_IRUSR | S_IWUSR)
    private static let invalid = Problem("摘录文件不可读、大小异常或为链接。已保留原文件。")
    private static let changed = Problem("本机摘录文件已有改动，未覆盖。请重新打开纸屿。")

    private static func openParent(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              !url.hasDirectoryPath, !url.lastPathComponent.isEmpty, !url.lastPathComponent.contains("/"),
              url.path.hasPrefix("/"),
              url.path.utf8.count < Int(PATH_MAX), !url.pathComponents.contains(".."),
              !url.pathComponents.contains("."), url.path.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw invalid }
        let fd = open(url.deletingLastPathComponent().path, directory)
        guard fd >= 0 || errno == ENOENT else { throw invalid }
        return fd
    }

    static func load(_ file: URL) throws -> Data? {
        let parent = try openParent(file)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        return try contents(parent, name: file.lastPathComponent)
    }

    private static func contents(_ parent: Int32, name: String) throws -> Data? {
        let fd = openat(parent, name, readOnly)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= ClippingPolicy.maxFileBytes else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try handle.read(upToCount: Int(info.st_size) + 1),
              bytes.count == Int(info.st_size) else { throw invalid }
        return bytes
    }

    private static func owns(_ fd: Int32, parent: Int32, name: String) -> Bool {
        var opened = stat(), current = stat()
        return fstat(fd, &opened) == 0 && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            && opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
            && (opened.st_mode & S_IFMT != S_IFREG || opened.st_nlink == 1)
    }

    static func publish(_ data: Data, to file: URL, replacing old: Data?,
                        commit: (Int32, () throws -> Void) throws -> Void) throws {
        let parent = try openParent(file)
        guard parent >= 0 else { throw Problem("本机摘录目录不可用。") }
        defer { close(parent) }
        guard flock(parent, LOCK_EX | LOCK_NB) == 0 else { throw Problem("摘录目录正忙，请稍后重试。") }
        defer { flock(parent, LOCK_UN) }
        let staging = "." + UUID().uuidString
        let fd = openat(parent, staging, create, privateFile)
        guard fd >= 0 else { throw Problem("无法创建摘录文件，请检查目录权限。") }
        var committed = false
        defer {
            if !committed, owns(fd, parent: parent, name: staging) { unlinkat(parent, staging, 0) }
            close(fd)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        let name = file.lastPathComponent
        guard try contents(parent, name: name) == old,
              owns(parent, parent: AT_FDCWD, name: file.deletingLastPathComponent().path),
              owns(fd, parent: parent, name: staging) else { throw changed }
        let flags = old == nil ? UInt32(RENAME_EXCL) : 0
        try commit(parent) {
            guard owns(parent, parent: AT_FDCWD, name: file.deletingLastPathComponent().path),
                  owns(fd, parent: parent, name: staging),
                  renameatx_np(parent, staging, parent, name, flags) == 0 else { throw changed }
            committed = true
        }
    }
}
