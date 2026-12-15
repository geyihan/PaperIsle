import Foundation
import IsleCore

/// A single committed read, keyed by the exact external ID (including any
/// occurrence suffix). The presentation model retains no PlanItem or catalog.
struct OmniSyncChanges: Sendable, Equatable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case added = "新增", completed = "完成", reopened = "重开", cancelled = "取消"
        case modified = "修改", missing = "失联", restored = "恢复"
        var id: Self { self }
        var label: String { rawValue }
    }

    enum Field: String, CaseIterable, Identifiable, Sendable {
        case planned = "计划时间", due = "截止时间", status = "状态", completed = "完成时间"
        case title = "标题", project = "项目", parent = "父任务", tags = "标签", recurrence = "重复规则"
        var id: Self { self }
        var label: String { rawValue }
    }

    private enum Labels {
        static let query = "同步搜索词"
        static let separator = " · ", arrow = " → ", space = " ", unset = "无"
        static let unavailable = "本次未找到来源，保留本机副本"
        static let returned = "已重新找到来源"
        static let occurrence = "新增重复任务的完成记录"
        static let date = Desktop.dateFormat.year()
        static let instant = date.hour().minute()
        static let milliseconds = 3
    }

    struct Row: Identifiable, Sendable, Equatable {
        let id: String
        let itemID: UUID
        let title: String
        let project: String?
        let kind: Kind
        let previousTitle: String?
        let previousProject: String?
        fileprivate let changes: [Change]
        var fields: [Field] { changes.map(\.field) }
        /// Titles and project paths are displayed separately in the expanded row.
        /// Return only fields with an actual before/after value here.
        var transitions: [String] {
            changes.compactMap { change in
                switch change {
                case .date, .status: change.description
                case .label: nil
                }
            }
        }
        var details: [String] {
            switch kind {
            case .missing: return [Labels.unavailable]
            case .restored: return [Labels.returned] + changes.map(\.description)
            case .completed where changes.isEmpty: return [Labels.occurrence]
            default: return changes.isEmpty ? [kind.label] : changes.map(\.description)
            }
        }
        var detail: String { details.joined(separator: Labels.separator) }

        fileprivate init(id: String, item: PlanItem, kind: Kind, previous: PlanItem? = nil, changes: [Change] = []) throws {
            // Only validate fields copied to the detail, not private scheduling
            // data or the entire catalog a second time.
            try PlanPolicy.check(item.title, Field.title.label, limit: PlanPolicy.maxTitle)
            try item.project?.validate()
            if let previous {
                try PlanPolicy.check(previous.title, Field.title.label, limit: PlanPolicy.maxTitle)
                try previous.project?.validate()
            }
            for case let .date(_, from, to, _) in changes {
                try PlanPolicy.validateDate(from)
                try PlanPolicy.validateDate(to)
            }
            self.id = id
            itemID = item.id
            title = item.title
            project = item.project?.fullName
            self.kind = kind
            previousTitle = previous?.title != title ? previous?.title : nil
            previousProject = previous?.project != item.project ? previous?.project?.fullName : nil
            self.changes = changes
        }
    }

    /// Format dates only as rows are displayed. Day-only legacy reads have
    /// insufficient information to claim a change in time of day.
    fileprivate enum Change: Sendable, Equatable {
        case label(Field)
        case status(PlanStatus, PlanStatus)
        case date(Field, from: Date?, to: Date?, exact: Bool = true)

        var field: Field {
            switch self {
            case .label(let field), .date(let field, _, _, _): field
            case .status: .status
            }
        }

        var description: String {
            if case let .status(from, to) = self {
                return field.label + Labels.space + from.label + Labels.arrow + to.label
            }
            guard case let .date(_, from, to, exact) = self else { return field.label }
            var format = exact ? Labels.instant : Labels.date
            if exact, let from, let to, from.formatted(format) == to.formatted(format) {
                format = format.second()
                if from.formatted(format) == to.formatted(format) {
                    format = format.secondFraction(.fractional(Labels.milliseconds)).timeZone(.iso8601(.short))
                }
            }
            let old = from?.formatted(format) ?? Labels.unset
            let new = to?.formatted(format) ?? Labels.unset
            return field.label + Labels.space + old + Labels.arrow + new
        }
    }

    let at: Date
    let firstRead: Bool
    let taskCount: Int
    let rows: [Row]
    private let counts: [Kind: Int]

    func count(_ kind: Kind?) -> Int {
        guard let kind else { return rows.count }
        return counts[kind, default: .zero]
    }

    /// Keep the committed comparison intact so undo can reveal the same batch.
    /// Match both identities: another task with the same title is unrelated.
    func retainingMissing(_ missing: [Row]) throws -> Self {
        try Task.checkCancellation()
        guard count(.missing) > .zero else { return self }
        guard missing.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        var retained = [UUID: String]()
        for row in missing {
            try Task.checkCancellation()
            guard row.kind == .missing, retained.updateValue(row.id, forKey: row.itemID) == nil
            else { throw PlanArchivePolicy.invalidSync }
        }
        let visible = try rows.filter { row in
            try Task.checkCancellation()
            return row.kind != .missing || retained[row.itemID] == row.id
        }
        guard visible.count < rows.count else { return self }
        var updated = counts
        updated[.missing] = count(.missing) - (rows.count - visible.count)
        return Self(at: at, firstRead: firstRead, taskCount: taskCount, rows: visible, counts: updated)
    }

    func search(_ query: String, kind: Kind? = nil) throws -> [Row] {
        try Self.search(query, in: rows, kind: kind)
    }

    static func search(_ query: String, in rows: [Row], kind: Kind? = nil) throws -> [Row] {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Labels.query, limit: PlannerLayout.filterLimit)
        guard rows.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        let term = query.clean
        if term.isEmpty && kind == nil { return rows }
        return try rows.filter { row in
            try Task.checkCancellation()
            guard kind == nil || kind == row.kind else { return false }
            return term.isEmpty || row.title.localizedCaseInsensitiveContains(term)
                || row.project?.localizedCaseInsensitiveContains(term) == true
                || row.previousTitle?.localizedCaseInsensitiveContains(term) == true
                || row.previousProject?.localizedCaseInsensitiveContains(term) == true
        }
    }

    /// All unresolved items, including those that went missing in older reads.
    static func missing(in items: [PlanItem]) throws -> [Row] {
        let index = try Index(items)
        return try index.order.compactMap { id in
            try Task.checkCancellation()
            guard let item = index[id], item.missing else { return nil }
            return try Row(id: id, item: item, kind: .missing)
        }
    }

    static func make(before: [PlanItem], beforeCatalog: OmniCatalog?, after: [PlanItem],
                     afterCatalog: OmniCatalog?, firstRead: Bool, at: Date) throws -> Self {
        try PlanPolicy.validateDate(at)
        let current = try Index(after)
        if firstRead {
            return Self(at: at, firstRead: true, taskCount: current.live, rows: [], counts: [:])
        }
        let prior = try Index(before)
        var rows = [Row](), counts = [Kind: Int]()
        func append(_ row: Row) {
            rows.append(row)
            counts[row.kind, default: .zero] += 1
        }
        for id in current.order {
            try Task.checkCancellation()
            guard let item = current[id] else { throw PlanArchivePolicy.invalidSync }
            guard let old = prior[id] else {
                guard !item.missing else { continue }
                let history = item.status == .done && TaskLinkPolicy.isOccurrenceID(id)
                append(try Row(id: id, item: item, kind: history ? .completed : .added))
                continue
            }
            if item.missing {
                if !old.missing { append(try Row(id: id, item: item, kind: .missing)) }
                continue
            }
            let changes = compare(id: id, old: old, new: item, before: beforeCatalog, after: afterCatalog)
            guard old.missing || !changes.isEmpty else { continue }
            let kind: Kind
            if old.missing { kind = .restored }
            else if old.status == item.status { kind = .modified }
            else {
                switch item.status {
                case .done: kind = .completed
                case .cancelled: kind = .cancelled
                case .todo, .doing: kind = old.status == .done || old.status == .cancelled ? .reopened : .modified
                }
            }
            append(try Row(id: id, item: item, kind: kind, previous: old, changes: changes))
        }
        // The store normally retains missing rows. Also handle a pair of
        // complete external snapshots without locally retained tombstones.
        for id in prior.order where current[id] == nil {
            try Task.checkCancellation()
            if let item = prior[id], !item.missing { append(try Row(id: id, item: item, kind: .missing)) }
        }
        guard rows.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        return Self(at: at, firstRead: false, taskCount: current.live, rows: rows, counts: counts)
    }

    private static func compare(id: String, old: PlanItem, new: PlanItem,
                                before: OmniCatalog?, after: OmniCatalog?) -> [Change] {
        var changes = [Change]()
        let exact = !old.missing && before?.plannedDates != nil && after?.plannedDates != nil
        let from = exact ? before?.plannedDates?[id] : old.remotePlan
        let to = exact ? after?.plannedDates?[id] : new.remotePlan
        if from != to { changes.append(.date(.planned, from: from, to: to, exact: exact)) }
        if old.due != new.due { changes.append(.date(.due, from: old.due, to: new.due)) }
        if old.status != new.status { changes.append(.status(old.status, new.status)) }
        if old.completed != new.completed {
            changes.append(.date(.completed, from: old.completed, to: new.completed))
        }
        if old.title != new.title { changes.append(.label(.title)) }
        if old.project != new.project { changes.append(.label(.project)) }
        if old.tags != new.tags && Set(old.tags) != Set(new.tags) { changes.append(.label(.tags)) }
        // An older reader or an absent task has no comparable parent or rule.
        if !old.missing, let before, let after {
            if before.parents[id] != after.parents[id] { changes.append(.label(.parent)) }
            if let a = before.completionStates?[id], let b = after.completionStates?[id],
               a.repeating != b.repeating || a.recurrence != b.recurrence || a.past != b.past {
                changes.append(.label(.recurrence))
            }
        }
        return changes
    }

    // PlanStore has already validated the complete archive and catalog. Build
    // bounded indexes in source order without re-walking local notes or moves.
    private struct Index {
        let items: [PlanItem]
        private var offsets = [String: Int]()
        private(set) var order = [String]()
        private(set) var live = Int.zero
        subscript(_ id: String) -> PlanItem? { offsets[id].map { items[$0] } }

        init(_ items: [PlanItem]) throws {
            try Task.checkCancellation()
            guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            self.items = items
            var ids = Set<UUID>()
            for (offset, item) in items.enumerated() where item.origin == .omniFocus {
                try Task.checkCancellation()
                guard let id = item.remoteID, TaskLinkPolicy.validID(id), ids.insert(item.id).inserted,
                      offsets.updateValue(offset, forKey: id) == nil, item.tags.count <= PlanPolicy.maxTags else {
                    throw PlanArchivePolicy.invalidSync
                }
                order.append(id)
                if !item.missing { live += 1 }
            }
            guard live <= PlanPolicy.maxRemote else { throw PlanArchivePolicy.full }
        }
    }
}
