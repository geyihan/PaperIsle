import Foundation
import IsleCore

/// Compare exactly the content that restoration replaces. Movement and manual sorting are kept.
struct HistoryComparison: Sendable {
    private enum Limits {
        static let exactLines = 600
        static let fingerprint = 12
        static let separator = "\n"
        static let empty = "无"
    }

    struct Field: Identifiable, Sendable {
        let label: String
        let old: String
        let new: String
        var id: String { label }
    }

    struct Line: Identifiable, Sendable {
        enum Kind: String, Sendable { case removed = "−", added = "+", same = " " }
        let id: Int
        let kind: Kind
        let content: String
    }

    let previous: Document
    let fields: [Field]
    let lines: [Line]
    let grouped: Bool
    var identical: Bool { fields.isEmpty && lines.isEmpty }

    init(previous: Document, current: Document) {
        self.previous = previous
        var fields = [Field]()
        func compare(_ label: String, _ old: String, _ new: String) {
            guard !old.utf8.elementsEqual(new.utf8) else { return }
            fields.append(.init(label: label, old: old.isEmpty ? Limits.empty : old,
                                new: new.isEmpty ? Limits.empty : new))
        }
        func attachment(_ source: Source, full: Bool = false) -> String {
            let digest = full ? source.digest : String(source.digest.prefix(Limits.fingerprint))
            let identity = full ? source.id.uuidString : String(source.id.uuidString.prefix(Limits.fingerprint))
            return source.name + " · " + digest + " · " + identity
        }
        func links(_ document: Document, full: Bool = false) -> String {
            document.references.keys.sorted().compactMap { label in
                document.references[label].map {
                    label + " · " + (full ? $0.uuidString : String($0.uuidString.prefix(Limits.fingerprint)))
                }
            }.joined(separator: Limits.separator)
        }
        compare("标题", previous.title, current.title)
        compare("标签", previous.tags.joined(separator: Limits.separator), current.tags.joined(separator: Limits.separator))
        for field in Set(previous.attributes.keys).union(current.attributes.keys).sorted() {
            compare("属性 · " + field, previous.attributes[field] ?? "", current.attributes[field] ?? "")
        }
        // Abbreviate fingerprints only for display. Copied or imported identities can share a prefix.
        let sources = previous.sources.map { attachment($0) }
        let latest = current.sources.map { attachment($0) }
        let expand = sources == latest && previous.sources != current.sources
        compare("资料", previous.sources.map { attachment($0, full: expand) }.joined(separator: Limits.separator),
                current.sources.map { attachment($0, full: expand) }.joined(separator: Limits.separator))
        let fullIDs = previous.references != current.references && links(previous) == links(current)
        compare("链接绑定", links(previous, full: fullIDs), links(current, full: fullIDs))
        self.fields = fields
        if previous.body.utf8.elementsEqual(current.body.utf8) {
            lines = []
            grouped = false
            return
        }

        // CollectionDifference may allocate quadratic work space for unrelated texts.
        // For long or byte-only changes, show two complete regions with common ends omitted.
        let old = previous.body.components(separatedBy: Limits.separator)
        let new = current.body.components(separatedBy: Limits.separator)
        var rows = [Line]()
        func append(_ kind: Line.Kind, _ text: String) {
            rows.append(Line(id: rows.count, kind: kind, content: text))
        }
        if old.count + new.count > Limits.exactLines || old == new {
            grouped = true
            let shortest = min(old.count, new.count)
            var start = 0, end = 0
            while start < shortest && old[start].utf8.elementsEqual(new[start].utf8) { start += 1 }
            while end < shortest - start && old[old.count - end - 1].utf8.elementsEqual(new[new.count - end - 1].utf8) {
                end += 1
            }
            if old.count - end > start {
                append(.removed, old[start..<(old.count - end)].joined(separator: Limits.separator))
            }
            if new.count - end > start {
                append(.added, new[start..<(new.count - end)].joined(separator: Limits.separator))
            }
        } else {
            grouped = false
            let delta = new.difference(from: old, by: { $0.utf8.elementsEqual($1.utf8) })
            var removed = Set<Int>()
            var added = Set<Int>()
            for change in delta {
                switch change {
                case let .remove(offset, _, _): removed.insert(offset)
                case let .insert(offset, _, _): added.insert(offset)
                }
            }
            var i = 0, j = 0
            while i < old.count || j < new.count {
                if removed.contains(i) {
                    append(.removed, old[i])
                    i += 1
                } else if added.contains(j) {
                    append(.added, new[j])
                    j += 1
                } else if i < old.count, j < new.count {
                    append(.same, old[i])
                    i += 1
                    j += 1
                } else { break }
            }
        }
        lines = rows
    }
}
