import Foundation
import OSLog
import IsleCore

enum ReadingPolicy {
    static let defaultFocus = true
    static let historyName = "reading.json"
    static let historyLimit = 256
    static let saveDelay: Duration = .milliseconds(450)
    static let maxPosition = Policy.maxRecord * 2
    static let matchLimit = 2_000
    static let maxHeadingDepth = MarkdownHeading.maxHeadingDepth
    static let outlineInterval = 50
    static let findDelay: Duration = .milliseconds(100)
    static let maxQueryBytes = Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size
    static let separator = "\n"
    static let headingPrefix = MarkdownHeading.headingPrefix
    static let markdown: Set<String> = ["md", "markdown"]
    static let linkScheme = "paperisle-reader"
    static let log = Logger(subsystem: Policy.subsystem, category: "reading")
    static func query(_ value: String) -> String {
        let trimmed = value.clean
        guard trimmed.utf8.count <= maxQueryBytes, trimmed.count <= Policy.maxQuery,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return "" }
        return trimmed
    }
}

struct ReadingMark: Codable, Equatable {
    let key: EntryKey
    let modified: Date
    let source: UUID?
    let offset: Int
    var isValid: Bool {
        (0...ReadingPolicy.maxPosition).contains(offset) && modified.timeIntervalSinceReferenceDate.isFinite
    }
}

struct ReadingRecord: Codable {
    var marks: [ReadingMark] = []
    func lookup(_ entry: Entry) -> ReadingMark? {
        guard let item = marks.first(where: { $0.key == entry.id }),
              item.modified == entry.doc.modified, item.isValid else { return nil }
        if let id = item.source, !entry.doc.sources.contains(where: { $0.id == id }) { return nil }
        return item
    }

    mutating func put(_ mark: ReadingMark) {
        guard mark.isValid else { return }
        marks.removeAll { $0.key == mark.key }
        marks.insert(mark, at: 0)
        if marks.count > ReadingPolicy.historyLimit { marks.removeLast(marks.count - ReadingPolicy.historyLimit) }
    }

    static func read(_ url: URL) throws -> Self {
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true,
              (flags.fileSize ?? Int.max) <= Desktop.maxSettings else { throw Problem("阅读记录文件异常。") }
        let record = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard record.marks.count <= ReadingPolicy.historyLimit, record.marks.allSatisfy(\.isValid),
              Set(record.marks.map(\.key)).count == record.marks.count else { throw Problem("阅读记录无效。") }
        return record
    }
}

/// The cache holds identifiers and UTF-16 anchors only. Never commit it to a shared library.
@MainActor
final class ReadingHistory {
    private let file: URL
    private var record = ReadingRecord()
    private var pending: Task<Void, Never>?
    private var dirty = false
    private var canWrite = true

    init(file: URL = Desktop.home.appending(path: ReadingPolicy.historyName), transient: Bool = false) {
        self.file = file
        if transient {
            canWrite = false
            return
        }
        if FileManager.default.fileExists(atPath: file.path) {
            do { record = try ReadingRecord.read(file) }
            catch {
                canWrite = false
                ReadingPolicy.log.error("Unreadable reading history, preserving original")
            }
        }
    }

    func lookup(_ entry: Entry) -> ReadingMark? { record.lookup(entry) }

    func remember(_ mark: ReadingMark) {
        guard mark.isValid, mark != record.marks.first else { return }
        record.put(mark)
        schedule()
    }

    func forget(_ key: EntryKey) {
        record.marks.removeAll { $0.key == key }
        schedule()
    }

    private func schedule() {
        guard canWrite else { return }
        dirty = true
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: ReadingPolicy.saveDelay)
            if !Task.isCancelled { self?.flush() }
        }
    }

    func flush() {
        pending?.cancel()
        pending = nil
        guard dirty, canWrite else { return }
        do {
            let data = try JSONEncoder().encode(record)
            guard data.count <= Desktop.maxSettings else { throw Problem("阅读记录体积异常。") }
            try data.write(to: file, options: .atomic)
            dirty = false
        } catch { ReadingPolicy.log.error("Failed to persist reading history") }
    }
}
