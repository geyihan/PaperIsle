import Foundation
import IsleCore
import OSLog

/// Only a user-initiated action reaches the destination. No library, file path,
/// query, script or client configuration crosses this boundary.
protocol TaskDestination: Sendable {
    func create(_ request: TaskSubmission) async throws -> TaskReceipt
    func statuses(_ ids: [String]) async throws -> [String: TaskLinkStatus]
}

struct TaskReceipt: Sendable { let id: String }

/// A destination must only use this error if creation definitely did not happen.
struct TaskNotCreated: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum TaskLinkStatus: String, Codable, Sendable {
    case open, completed, dropped, missing
    var label: String {
        switch self {
        case .open: "未完成"
        case .completed: "已完成"
        case .dropped: "已放弃"
        case .missing: "未找到"
        }
    }

    var symbol: String {
        switch self {
        case .open: "circle"
        case .completed: "checkmark.circle.fill"
        case .dropped: "minus.circle"
        case .missing: "questionmark.circle"
        }
    }
}

enum TaskLinkPolicy {
    static let maxPerDocument = 32
    static let maxID = 128
    static let maxTitle = 200
    static let suggestedTitle = 50
    static let maxName = 120
    static let maxTags = 16
    static let maxNote = 4_096
    static let maxTagInput = (maxName + 1) * maxTags
    static let tagSeparators = CharacterSet(charactersIn: ",，")
    static let controls = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\r\n\t"))
    static let idScalars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
    private static let occurrenceSeparator: Unicode.Scalar = "."
    private static let occurrenceDigits = CharacterSet(charactersIn: "0123456789")
    static let firstDue = Date(timeIntervalSince1970: 0)
    static let lastDue = Date.distantFuture
    static let host = "task"
    static let routeParts = 4
    static let remotePrefix = "omnifocus:///task/"
    static let menu = "OmniFocus 任务…"
    static let createMenu = "创建或关联 OmniFocus 任务…"
    static let log = Logger(subsystem: Policy.subsystem, category: "task-destination")
    static let confirmUnknown = "任务可能已创建。请在 OmniFocus 中核对，找到后可粘贴任务链接恢复关联。"

    static func validID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxID else { return false }
        return id.unicodeScalars.allSatisfy(idScalars.contains) || isOccurrenceID(id)
    }

    /// OmniFocus gives completed occurrences their own identifiers. The dot
    /// separates a normal ID and an ASCII decimal suffix, never a path.
    static func isOccurrenceID(_ id: String) -> Bool {
        let scalars = id.unicodeScalars
        guard id.utf8.count <= maxID, let separator = scalars.firstIndex(of: occurrenceSeparator),
              separator != scalars.startIndex, scalars[..<separator].allSatisfy(idScalars.contains) else {
            return false
        }
        let suffix = scalars[separator...].dropFirst()
        return !suffix.isEmpty && suffix.allSatisfy(occurrenceDigits.contains)
    }

    static func isOccurrence(_ id: String, of source: String) -> Bool {
        isOccurrenceID(id) && id.hasPrefix(source + String(occurrenceSeparator))
    }

    static func occurrenceSource(_ id: String) -> String? {
        guard isOccurrenceID(id), let end = id.unicodeScalars.firstIndex(of: occurrenceSeparator) else { return nil }
        return String(id[..<end])
    }

    static func validateTitle(_ title: String) throws {
        try validateSingle(title, field: "任务名称", limit: maxTitle)
    }

    static func validateSingle(_ text: String, field: String, limit: Int = maxName) throws {
        guard text.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size,
              text.rangeOfCharacter(from: .newlines) == nil,
              try text.checked(field, limit: limit) == text else {
            throw Problem("\(field)须为单行，最多 \(limit) 个字符。")
        }
    }

    static func taskID(_ input: String) throws -> String {
        let bad = Problem("请粘贴 OmniFocus 中单个任务的链接。")
        guard input.utf8.count <= remotePrefix.utf8.count + maxID, input.hasPrefix(remotePrefix) else { throw bad }
        let id = String(input.dropFirst(remotePrefix.count))
        guard validID(id), remotePrefix + id == input else { throw bad }
        return id
    }

    static func remoteURL(_ id: String) throws -> URL {
        guard validID(id), let url = URL(string: remotePrefix + id) else { throw Problem("任务标识无效。") }
        return url
    }
}

/// The legacy fields contain names only. An explicit ID selection (even an
/// empty one for Inbox) goes through the ID-based writer as a separate mode.
struct TaskFacetSelection: Equatable, Sendable {
    static let projectLimit = 1
    static let invalid = Problem("项目或标签选择无效，请刷新目录后重新选择。")
    var projectIDs: [String] = []
    var tagIDs: [String] = []

    func validate() throws {
        guard projectIDs.count <= Self.projectLimit, tagIDs.count <= TaskLinkPolicy.maxTags,
              projectIDs.allSatisfy(TaskLinkPolicy.validID), tagIDs.allSatisfy(TaskLinkPolicy.validID),
              Set(tagIDs).count == tagIDs.count else { throw Self.invalid }
    }

    func validate(in catalog: OmniCatalog) throws {
        try validate()
        guard let tags = catalog.tags,
              Set(projectIDs).isSubset(of: Set(catalog.projects.map(\.id))),
              Set(tagIDs).isSubset(of: Set(tags.map(\.id))) else { throw Self.invalid }
    }
}

struct TaskSubmission: Sendable {
    let title: String
    let note: String
    let project: String?
    let tags: [String]
    let due: Date?
    var selectedIDs: TaskFacetSelection? = nil

    func validate() throws {
        typealias P = TaskLinkPolicy
        try P.validateTitle(title)
        guard note.utf8.count <= P.maxNote * MemoryLayout<Unicode.Scalar>.size,
              !note.clean.isEmpty, note.count <= P.maxNote, note.rangeOfCharacter(from: P.controls) == nil else {
            throw Problem("任务备注格式异常或超过 \(P.maxNote) 个字符。")
        }
        if let selectedIDs {
            guard project == nil, tags.isEmpty else { throw TaskFacetSelection.invalid }
            try selectedIDs.validate()
            try PlanPolicy.validateDate(due)
        }
        if let project { try P.validateSingle(project, field: "项目名") }
        guard tags.count <= P.maxTags else { throw Problem("最多填写 \(P.maxTags) 个标签。") }
        var seen = Set<String>()
        for tag in tags {
            try P.validateSingle(tag, field: "标签")
            guard seen.insert(tag).inserted else { throw Problem("标签重复，请只填写一次。") }
        }
        if let due {
            guard due.timeIntervalSinceReferenceDate.isFinite, (P.firstDue...P.lastDue).contains(due) else {
                throw Problem("截止时间超出范围。")
            }
        }
    }
}

/// IDs only. A local link can recover a precise selection on this Mac. On
/// another Mac the same address still identifies the parent document.
struct TaskBacklink: Equatable, Sendable {
    let key: EntryKey
    let id: UUID
    var address: String {
        "\(Desktop.scheme)://\(TaskLinkPolicy.host)/\(key.library)/\(key.document)/\(id)"
    }

    private static let addressBytes = Self(key: .init(library: UUID(), document: UUID()), id: UUID()).address.utf8.count

    static func parse(_ url: URL) -> Self? {
        guard url.scheme == Desktop.scheme, url.host == TaskLinkPolicy.host,
              url.absoluteString.utf8.count == addressBytes,
              url.pathComponents.count == TaskLinkPolicy.routeParts,
              let library = UUID(uuidString: url.pathComponents[1]),
              let document = UUID(uuidString: url.pathComponents[2]),
              let id = UUID(uuidString: url.pathComponents[3]) else { return nil }
        let route = Self(key: EntryKey(library: library, document: document), id: id)
        guard route.address.lowercased() == url.absoluteString.lowercased() else { return nil }
        return route
    }
}

struct TaskDraft {
    typealias P = TaskLinkPolicy
    let route: TaskBacklink
    let anchor: Clipping?
    private let documentSource: String
    var source: String { includeQuote ? (anchor?.attribution ?? documentSource) : documentSource }
    var title: String
    var project = ""
    var tagText = ""
    var selectedIDs: TaskFacetSelection?
    private let selectionTitle: String
    private let documentTitle: String
    var includeQuote = true {
        didSet {
            let automatic = oldValue ? selectionTitle : documentTitle
            if title == automatic { title = includeQuote ? selectionTitle : documentTitle }
        }
    }
    var due: Date?

    init(entry: Entry, anchor: Clipping?) {
        route = TaskBacklink(key: entry.id, id: UUID())
        self.anchor = anchor
        documentSource = [entry.libraryName, entry.doc.title].joined(separator: " · ")
        let line = anchor?.quote.split(whereSeparator: \.isNewline).first.map(String.init) ?? entry.doc.title
        documentTitle = entry.doc.title
        selectionTitle = String(line.prefix(P.suggestedTitle)).replacingOccurrences(of: "\t", with: " ").clean
        title = anchor == nil ? documentTitle : selectionTitle
    }

    var note: String {
        [includeQuote ? anchor?.quote : nil, source, route.address].compactMap { $0 }.joined(separator: "\n\n")
    }

    func submission() throws -> TaskSubmission {
        guard anchor == nil || anchor?.key == route.key else { throw Problem("选区与文档不匹配，请重新选择。") }
        try anchor?.validate()
        guard tagText.utf8.count <= P.maxTagInput * MemoryLayout<Unicode.Scalar>.size,
              tagText.count <= P.maxTagInput, project.utf8.count <= P.maxName * MemoryLayout<Unicode.Scalar>.size,
              title.utf8.count <= P.maxTitle * MemoryLayout<Unicode.Scalar>.size,
              [title, project, tagText].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil })
        else { throw Problem("任务名、项目或标签过长，或含换行与控制字符。") }
        let tags = tagText.clean.isEmpty ? [] : tagText.components(separatedBy: P.tagSeparators).map(\.clean)
        let request = TaskSubmission(title: title.clean, note: note, project: project.clean.isEmpty ? nil : project.clean,
                                     tags: tags, due: due, selectedIDs: selectedIDs)
        try request.validate()
        return request
    }
}
