import Foundation
import IsleCore

/// Only link identities travel between the two indexes. Neither the document
/// nor the external task is a destination for a local association change.
enum ExistingTaskLink {
    static let unavailable = Problem("任务没有同步、已取消或属于历史记录。请重新读取后核对。")
    static let staleDocument = Problem("文档已变化或无法访问，请重新选择。")
    static let busy = Problem("任务或资料正在更新，请稍后重试。")
    private static let ellipsis = "…"

    static func canAttach(_ item: PlanItem) -> Bool {
        guard item.origin == .omniFocus, !item.missing, item.status == .todo || item.status == .done,
              let id = item.remoteID, TaskLinkPolicy.validID(id) else { return false }
        return !TaskLinkPolicy.isOccurrenceID(id)
    }

    static func canAttach(_ item: PlanItem, catalog: OmniCatalog?) -> Bool {
        guard canAttach(item), let id = item.remoteID else { return false }
        return isCurrent(id, catalog: catalog)
    }

    static func isCurrent(_ taskID: String, catalog: OmniCatalog?) -> Bool {
        var id = taskID
        // The editor evaluates one row, so walk its ancestry instead of
        // reconstructing the entire task tree on every keystroke.
        for _ in 0..<PlanPolicy.maxDepth {
            guard catalog?.completionStates?[id]?.past != true,
                  !TaskLinkPolicy.isOccurrenceID(id) else { return false }
            guard let parent = catalog?.parents[id] else { return true }
            id = parent
        }
        return false
    }

    static func status(_ item: PlanItem) -> TaskLinkStatus {
        if item.missing { return .missing }
        switch item.status {
        case .todo, .doing: return .open
        case .done: return .completed
        case .cancelled: return .dropped
        }
    }

    /// Preserve the v1 archive limit without abbreviating the actual plan or
    /// splitting graphemes. The synced task supplies its full title for display.
    static func fallbackTitle(_ title: String) -> String {
        let limit = TaskLinkPolicy.maxTitle
        let bytes = limit * MemoryLayout<Unicode.Scalar>.size
        if title.count <= limit, title.utf8.count <= bytes { return title }
        var prefix = ""
        for character in title.prefix(limit - ellipsis.count) {
            guard prefix.utf8.count + character.utf8.count + ellipsis.utf8.count <= bytes else { break }
            prefix.append(character)
        }
        return prefix.clean + ellipsis
    }

    static func apply(_ link: TaskLink?, to item: inout PlanItem) {
        if let key = link?.key, let links = item.materials, links.contains(where: { $0.key == key }) {
            // A receipt recovered by another window is authoritative.
            let rest = links.filter { $0.key != key }
            item.materials = rest.isEmpty ? nil : rest
        }
        item.key = link?.key
        item.anchor = link?.anchor
        item.libraryName = link?.anchor?.libraryName
    }

    static func project(_ links: [TaskLink], onto items: inout [PlanItem]) {
        var byID = [String: TaskLink]()
        for link in links {
            if let id = link.remoteID { byID[id] = link }
        }
        for index in items.indices where items[index].origin == .omniFocus {
            let link = items[index].remoteID.flatMap { byID[$0] }
            guard items[index].key != link?.key || items[index].anchor != link?.anchor ||
                    items[index].libraryName != link?.anchor?.libraryName else { continue }
            apply(link, to: &items[index])
        }
    }
}

extension PlanStore {
    func linkedTask(for link: TaskLink) throws -> PlanItem {
        guard let id = link.remoteID, let source = taskLinks.items.first(where: { $0.id == link.id }),
              source.remoteID == id, source.key == link.key, source.anchor == link.anchor,
              let item = items.first(where: { $0.remoteID == id && $0.key == source.key && $0.anchor == source.anchor })
        else { throw TaskLinkArchivePolicy.stale }
        try checkRevision(generation)
        try taskLinks.checkRevision()
        return item
    }

    func attachDocument(_ item: PlanItem, to entry: Entry, anchor: Clipping? = nil,
                        version: UUID) throws -> PlanItem {
        try attachDocument(item, to: entry, anchor: anchor, version: version, verifyBeforeCommit: {})
    }

    func attachDocument(_ item: PlanItem, to entry: Entry, anchor: Clipping? = nil,
                        version: UUID, verifyBeforeCommit: () throws -> Void) throws -> PlanItem {
        guard issue == nil, generation == version, items.contains(item) else { throw PlanArchivePolicy.stale }
        guard let remoteID = item.remoteID, let lastSync,
              ExistingTaskLink.canAttach(item, catalog: catalog) else { throw ExistingTaskLink.unavailable }
        guard item.key == nil, !item.documentKeys.contains(entry.id) else { throw TaskLinkArchivePolicy.duplicateID }
        try item.validate()
        if let anchor {
            try anchor.validate()
            guard anchor.key == entry.id, anchor.modified == entry.doc.modified, anchor.note.isEmpty,
                  ClippingAnchor.locate(anchor, entry: entry, page: ReadingPage(entry: entry, sourceID: anchor.sourceID)) != nil
            else { throw TaskLinkArchivePolicy.invalidAnchor }
        }
        let now = Date()
        let link = TaskLink(id: UUID(), key: entry.id, anchor: anchor,
                            title: ExistingTaskLink.fallbackTitle(item.title), created: now,
                            remoteID: remoteID, status: ExistingTaskLink.status(item), checked: now, snapshotAt: lastSync)
        var updated = item
        ExistingTaskLink.apply(link, to: &updated)
        try updated.validate()
        try taskLinks.attach(link) {
            try verifyBeforeCommit()
            try self.checkRevision(version)
        }
        reconcileTaskLinks()
        return updated
    }

    func detachDocument(_ item: PlanItem, version: UUID) throws -> PlanItem {
        guard issue == nil, generation == version, items.contains(item), item.origin == .omniFocus,
              let id = item.remoteID, let key = item.key,
              let link = taskLinks.items.first(where: { $0.remoteID == id && $0.key == key && $0.anchor == item.anchor })
        else { throw PlanArchivePolicy.stale }
        try taskLinks.removeDocumentLink(link) { try self.checkRevision(version) }
        reconcileTaskLinks()
        var updated = item
        ExistingTaskLink.apply(nil, to: &updated)
        return updated
    }

    func removeDocumentLink(_ link: TaskLink) throws {
        try taskLinks.removeDocumentLink(link)
        reconcileTaskLinks()
    }

    func displayTaskLinks(for key: EntryKey) -> [TaskLink] {
        let links = taskLinks.items.filter { $0.key == key }
        let ids = Set(links.compactMap(\.remoteID))
        var current = [String: PlanItem]()
        if issue == nil, !ids.isEmpty {
            for item in items where item.origin == .omniFocus {
                if let id = item.remoteID, ids.contains(id) { current[id] = item }
            }
        }
        return links.map { link in
            guard let id = link.remoteID else { return link }
            let item = current[id]
            let newer = item != nil && (lastSync ?? .distantPast) >= (link.observedAt ?? .distantPast)
            return TaskLink(id: link.id, key: link.key, anchor: link.anchor,
                            title: item?.title ?? link.title, created: link.created, remoteID: id,
                            status: newer ? item.map(ExistingTaskLink.status) : link.status,
                            checked: newer ? lastSync : link.observedAt)
        }
    }
}

extension Workspace {
    func openLinkedTask(_ link: TaskLink) throws {
        try checkLocalLinkAccess()
        guard case let .taskLinks(entry, _) = panel, entry.id == link.key else { throw TaskLinkArchivePolicy.stale }
        panel = .planner(try plans.linkedTask(for: link))
    }

    private func checkLocalLinkAccess() throws {
        guard omniEnabled else { throw ExtensionPreferences.unavailable }
        guard !inProgress, !taskTransfer.busy, !omniWrites.busy, omniRefresh.reading == nil else {
            throw ExistingTaskLink.busy
        }
    }

    func attachExistingTask(_ item: PlanItem, to entry: Entry, anchor: Clipping? = nil,
                            version: UUID) throws -> PlanItem {
        try attachExistingTask(item, to: entry, anchor: anchor, version: version, verifyBeforeCommit: {})
    }

    func attachExistingTask(_ item: PlanItem, to entry: Entry, anchor: Clipping? = nil,
                            version: UUID, verifyBeforeCommit: () throws -> Void) throws -> PlanItem {
        try checkLocalLinkAccess()
        guard isTaskSourceCurrent(entry) else { throw ExistingTaskLink.staleDocument }
        return try plans.attachDocument(item, to: entry, anchor: anchor, version: version,
                                        verifyBeforeCommit: verifyBeforeCommit)
    }

    func detachTaskDocument(_ item: PlanItem, version: UUID) throws -> PlanItem {
        try checkLocalLinkAccess()
        return try plans.detachDocument(item, version: version)
    }

    func removeDocumentLink(_ link: TaskLink) throws {
        try checkLocalLinkAccess()
        try plans.removeDocumentLink(link)
    }

    func displayTaskLinks(for key: EntryKey) -> [TaskLink] {
        guard omniEnabled else { return [] }
        return plans.displayTaskLinks(for: key)
    }
}
