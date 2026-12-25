import Foundation
import OSLog

package enum FolderIcon: String, Codable, CaseIterable, Sendable {
    case folder = "folder", archive = "archivebox", book = "book", project = "briefcase"
    case team = "person.2", tools = "wrench.and.screwdriver", heart = "heart", idea = "lightbulb"
}

package enum FolderColor: String, Codable, CaseIterable, Sendable {
    case standard = "默认", cinnabar = "朱红", ochre = "赭黄", green = "松绿", blue = "湖蓝", purple = "紫色"
}

package struct FolderProfile: Codable, Hashable, Sendable {
    package var summary: String
    package var owner: String
    package var color: FolderColor
    package var icon: FolderIcon
    package var order: Int?

    package init(summary: String = "", owner: String = "", color: FolderColor = .standard,
                 icon: FolderIcon = .folder, order: Int? = nil) {
        self.summary = summary
        self.owner = owner
        self.color = color
        self.icon = icon
        self.order = order
    }

    package func validate() throws {
        if let order, !Details.folderRanks.contains(order) { throw LibraryFormat.invalid }
        if !owner.isEmpty { try Details.validate(owner, label: "维护人", limit: Policy.maxName) }
        if !summary.isEmpty { try Details.validate(summary, label: "文件夹简介", limit: Policy.maxFolderSummary) }
    }
}

package enum Details {
    package static let folderRanks = Range(Int.zero...Policy.maxRecord)
    package static let documentRanks = Int.zero..<Policy.maxTopics

    package static func validate(_ raw: String, label: String, limit: Int) throws {
        guard raw.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size,
              try raw.checked(label, limit: limit) == raw else { throw Problem("\(label)过长或首尾有空格。") }
    }

    package static func validateAttributes(_ fields: [String: String]) throws {
        guard fields.count <= Policy.maxAttributes else { throw Problem("最多可添加 \(Policy.maxAttributes) 个属性。") }
        var used = Set<String>()
        for (name, value) in fields {
            try validate(name, label: "属性名称", limit: Policy.maxAttributeName)
            try validate(value, label: "属性值", limit: Policy.maxAttributeValue)
            guard used.insert(Organization.key(name)).inserted else { throw Problem("属性名称重复。") }
        }
    }

    package static func ranks(_ supplied: [UUID], expected: [UUID]) throws -> [UUID: Int] {
        guard !supplied.isEmpty, supplied.count == expected.count, Set(supplied) == Set(expected)
        else { throw Problem("同级内容已变化，请刷新后重新排序。") }
        return Dictionary(supplied.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Reuse an empty slot. If occupied, append without renumbering live siblings
    /// (their positions also participate in draft and subscription fingerprints).
    package static func restoredRank(_ saved: Int, occupied: [Int], in valid: Range<Int>) throws -> Int {
        guard valid.contains(saved), occupied.allSatisfy(valid.contains) else { throw LibraryFormat.invalid }
        let used = Set(occupied)
        guard used.contains(saved), let last = used.max() else { return saved }
        let append = valid.index(after: last)
        let slot = valid.contains(append) ? append : valid.first { !used.contains($0) }
        guard let slot else { throw LibraryFormat.invalid }
        Policy.logger.info("Reassigned occupied sibling rank on recovery")
        return slot
    }
}

/// Bind the label typed by the author to an immutable document ID, within one library.
/// An unresolved label never silently points to one of several equally named documents.
package enum WikiLinks {
    package enum Change: Hashable, Sendable {
        case bind(label: String, targetID: UUID)
        case add(label: String, targetID: UUID)
    }

    package enum Resolution: Sendable {
        case automatic
        /// For a validated status or checkbox change, retain even unresolved labels.
        case preserve
        /// Recompute the requested single-label change from the locked disk snapshot.
        case manual(Change)
    }

    private static let pattern = try? NSRegularExpression(pattern: #"\[\[([^\[\]\r\n]+)\]\]"#)
    private static let inlineCode = try? NSRegularExpression(pattern: #"(\x60+)[^\x60\r\n]*\1"#)

    package static func spans(in text: String) -> [(label: String, range: NSRange)] {
        guard let pattern, text.contains(Syntax.opening) else { return [] }
        let source = text as NSString
        let full = NSRange(location: 0, length: source.length)
        let ignored = inlineCode?.matches(in: text, range: full) ?? []
        var cursor = ignored.startIndex
        return pattern.matches(in: text, range: full).compactMap { match in
            while cursor < ignored.endIndex && NSMaxRange(ignored[cursor].range) <= match.range.location {
                cursor += 1
            }
            if cursor < ignored.endIndex && NSLocationInRange(match.range.location, ignored[cursor].range) { return nil }
            let name = source.substring(with: match.range(at: 1)).clean
            guard (try? validateLabel(name)) != nil else { return nil }
            return (name, match.range)
        }
    }

    package static func bindings(for document: Document, prior: Document?, in library: [Document]) throws -> [String: UUID] {
        // A metadata-only save must not remove bindings recorded by older
        // parsers, even if a label is now hidden inside an indented fence.
        var links: [String: UUID] = [:]
        if let prior, prior.body.utf8.elementsEqual(document.body.utf8) { links = prior.references }
        guard document.body.contains(Syntax.opening) else { return links }
        let candidates = Dictionary(grouping: library.filter { $0.id != document.id }, by: { Organization.key($0.title) })
        for name in try counts(in: document.body).keys {
            if let bound = prior?.references[name] {
                links[name] = bound
            } else if let targets = candidates[Organization.key(name)], targets.count == 1 {
                links[name] = targets.first?.id
            }
            guard links.count <= Policy.maxReferences else { throw tooMany }
        }
        return links
    }
}
