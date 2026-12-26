import Foundation
import IsleCore

enum MarkdownWikiPolicy {
    static let opening = DocumentAddition.opening
    static let closing = "]]"
    static let delimiters = CharacterSet(charactersIn: opening + closing)
    static let maximum = 6
    static let excerptLength = 112
    static let changed = Problem("关联目标或光标已变化，请重新选择文档。")
    static let tooMany = Problem("单篇文档最多关联 \(Policy.maxReferences) 个标题。")
    static let action = "插入文档链接"
    static let hint = "输入 [[ 按标题、标签或文件夹搜索本库文档"
    static let symbol = "link"
    static let instructions = "↑↓ 选择    Tab / ↩ 插入    Esc 取消"
    static let noResults = "没有唯一匹配的可关联文档"
    static let blocked = Problem("请在普通正文中选择单行标题，或将光标移到需要插入链接的位置。")
    static let noBody = "这篇文档只有附件"
}

/// All coordinates are UTF-16 ranges in the unmodified Markdown source.
struct MarkdownWikiQuery: Equatable, Sendable {
    private typealias Rule = MarkdownWikiPolicy
    let range: NSRange
    let selection: NSRange
    let text: String

    init?(in body: String, selection: NSRange) {
        guard selection.length == .zero, selection.location >= Rule.opening.utf16.count,
              body.utf8.count <= Policy.maxRecord, (try? MarkdownPolicy.check(selection, in: body)) != nil else { return nil }
        let source = body as NSString
        let start = max(.zero, selection.location - MarkdownPolicy.fieldBytes - Rule.opening.utf16.count)
        let opening = source.range(of: Rule.opening, options: [.backwards, .literal],
                                   range: NSRange(location: start, length: selection.location - start))
        guard opening.location != NSNotFound else { return nil }
        let query = source.substring(with: NSRange(location: NSMaxRange(opening), length: selection.location - NSMaxRange(opening)))
        guard query.rangeOfCharacter(from: Rule.delimiters) == nil, (try? MarkdownPolicy.field(query)) != nil,
              Self.allows(body, at: opening.location) else { return nil }
        let suffix = source.substring(with: NSRange(location: selection.location,
            length: min(Rule.closing.utf16.count, source.length - selection.location)))
        let closing = suffix.prefix { Rule.closing.contains($0) }.utf16.count
        let range = NSRange(location: opening.location, length: selection.location - opening.location + closing)
        guard (try? MarkdownPolicy.check(range, in: body)) != nil else { return nil }
        // Never replace just the first half of an already complete label.
        let line = source.lineRange(for: opening)
        if let span = WikiLinks.spans(in: source.substring(with: line)).first(where: {
            $0.range.location + line.location == opening.location
        }), NSMaxRange(span.range) + line.location > NSMaxRange(range) { return nil }
        self.range = range
        self.selection = selection
        text = query.clean
    }

    private static func allows(_ body: String, at offset: Int) -> Bool {
        guard let plan = try? LiveMarkdown(body),
              let line = plan.lines.first(where: { NSLocationInRange(offset, $0.range) }),
              line.block != .fence, line.block != .code,
              !line.spans.contains(where: { $0.style == .code && NSLocationInRange(offset, $0.range) }),
              !plan.tables.contains(where: { NSLocationInRange(offset, $0.range) }) else { return false }
        return true
    }

    static func label(in body: String, at offset: Int) -> String? {
        let source = body as NSString
        guard offset >= .zero, offset < source.length, body.utf8.count <= Policy.maxRecord else { return nil }
        let line = source.lineRange(for: NSRange(location: offset, length: .zero))
        let text = source.substring(with: line)
        guard let span = WikiLinks.spans(in: text).first(where: { NSLocationInRange(offset - line.location, $0.range) }),
              allows(body, at: line.location + span.range.location) else { return nil }
        return span.label
    }
}

/// Mirrors the writer's title folding and saved label bindings. A deleted or
/// renamed target never silently redirects an existing label to a namesake.
struct MarkdownWiki: Sendable {
    struct Identity: Equatable, Sendable {
        let source: EntryKey
        let revision: UUID
        let root: URL
    }
    struct Item: Identifiable, Sendable {
        let id: UUID
        let title: String
        let owner: Identity
        var context: String = ""
    }
    private typealias Rule = MarkdownWikiPolicy
    private enum Match: Int { case exact, prefix, substring, tag, folder }
    let identity: Identity
    let library: Library
    private let original: Document

    init?(original: Document, library: Library) {
        guard library.root.isFileURL, library.documents.count <= Policy.maxTopics,
              Set(library.documents.map(\.id)).count == library.documents.count else { return nil }
        if let current = library.documents.first(where: { $0.id == original.id }) {
            guard current == original, current.body.utf8.elementsEqual(original.body.utf8) else { return nil }
        }
        identity = Identity(source: EntryKey(library: library.id, document: original.id),
                            revision: library.revision, root: library.root)
        self.library = library
        self.original = original
    }

    func search(_ query: String) -> [Item] {
        guard (try? MarkdownPolicy.field(query)) != nil else { return [] }
        let term = Organization.key(query)
        let counts = DocumentAddition.titleCounts(in: library, excluding: original.id)
        let folders = Dictionary(library.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var paths = [UUID: String]()
        func path(_ document: Document) -> String {
            guard let id = document.folderID else { return "" }
            if let cached = paths[id] { return cached }
            var next: UUID? = id
            var seen = Set<UUID>()
            var components = [String]()
            while let current = next, seen.insert(current).inserted, let folder = folders[current] {
                components.append(folder.name)
                next = folder.parentID
            }
            let value = components.reversed().joined(separator: " / ")
            paths[id] = value
            return value
        }
        var ranked = [(Match, Document)]()
        for doc in library.documents where doc.id != original.id {
            if Task.isCancelled { return [] }
            let key = Organization.key(doc.title)
            guard counts[key] == 1 else { continue }
            let match: Match
            if key == term { match = .exact }
            else if term.isEmpty || key.hasPrefix(term) { match = .prefix }
            else if key.contains(term) { match = .substring }
            else if doc.tags.contains(where: { Organization.key($0).contains(term) }) { match = .tag }
            else if Organization.key(path(doc)).contains(term) { match = .folder }
            else { continue }
            ranked.append((match, doc))
        }
        ranked.sort {
            if $0.0 != $1.0 { return $0.0.rawValue < $1.0.rawValue }
            if $0.1.modified != $1.1.modified { return $0.1.modified > $1.1.modified }
            return $0.1.id.uuidString < $1.1.id.uuidString
        }
        var rows = [Item]()
        for (match, doc) in ranked {
            guard DocumentAddition.linkIssue(doc, from: original, counts: counts) == nil else { continue }
            let note = match == .tag ? doc.tags.first(where: { Organization.key($0).contains(term) }) : nil
            rows.append(Item(id: doc.id, title: doc.title, owner: identity, context: note.map { "#" + $0 } ?? path(doc)))
            if rows.count == Rule.maximum { break }
        }
        return rows
    }

    func edit(_ item: Item, request: MarkdownWikiQuery, body: String, selection: NSRange) throws -> MarkdownEdit {
        guard item.owner == identity, MarkdownWikiQuery(in: body, selection: selection) == request,
              let target = library.documents.first(where: { $0.id == item.id }),
              target.title.utf8.elementsEqual(item.title.utf8) else { throw Rule.changed }
        let markup = try DocumentAddition.link(item.id).appending(to: "", from: original, in: library)
        let caret = NSRange(location: request.range.location + markup.utf16.count, length: .zero)
        let edit = MarkdownEdit(range: request.range, replacement: markup, selection: caret)
        let proposed = try edit.applying(to: body)
        guard MarkdownWikiQuery.label(in: proposed, at: request.range.location) == item.title else { throw Rule.changed }
        let labels = try WikiLinks.counts(in: proposed)
        guard labels[item.title] != nil else { throw Rule.changed }
        if labels.count > Policy.maxReferences {
            let counts = DocumentAddition.titleCounts(in: library, excluding: original.id)
            let bound = labels.keys.filter { original.references[$0] != nil || counts[Organization.key($0)] == 1 }
            guard bound.count <= Policy.maxReferences else { throw Rule.tooMany }
        }
        return edit
    }

    func preview(label: String) -> Document? {
        guard (try? WikiLinks.validateLabel(label)) != nil else { return nil }
        if let id = original.references[label] {
            return library.documents.first { $0.id == id && id != original.id }
        }
        let key = Organization.key(label)
        let matches = library.documents.filter { $0.id != original.id && Organization.key($0.title) == key }
        return matches.count == 1 ? matches.first : nil
    }
}
