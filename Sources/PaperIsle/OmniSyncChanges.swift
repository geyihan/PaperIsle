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
        case flagged = "旗标", estimatedMinutes = "预计时长", deferDate = "推迟时间"
        case sequential = "子任务顺序", completedByChildren = "子任务全部完成时自动完成"
        var id: Self { self }
        var label: String { rawValue }
    }

    private enum Labels {
        static let query = "同步搜索词"
        static let separator = " · ", arrow = " → ", space = " ", unset = "无"
        static let unavailable = "本次未找到来源，保留本机副本"
        static let returned = "已重新找到来源"
        static let occurrence = "新增重复任务的完成记录"
        static let conflict = "排期冲突 · 同步前本机计划日", unplanned = "未排期"
        static let sameProjectName = "已移至同名的另一项目", sameParentName = "已移至同名的另一父任务"
        static let sameTagName = "更换了同名标签", tagSeparator = "、"
        static let enabled = "开启", disabled = "关闭", serial = "顺序", parallel = "并行"
        static let history = "历史实例", externalRule = "重复（在 OmniFocus 中查看规则）"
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
        let scheduleConflict: Bool
        private let previousLocalDay: Date?
        fileprivate let changes: [Change]
        var fields: [Field] { changes.map(\.field) }
        private var conflictDetail: [String] {
            guard scheduleConflict else { return [] }
            return [Labels.conflict + Labels.space + (previousLocalDay?.formatted(Labels.date) ?? Labels.unplanned)]
        }
        /// Titles and project paths are displayed separately in the expanded row.
        /// Return only fields with an actual before/after value here.
        var transitions: [String] {
            conflictDetail + changes.compactMap { change in
                if case .label = change { return nil }
                return change.description
            }
        }
        var details: [String] {
            switch kind {
            case .missing: return [Labels.unavailable]
            case .restored: return [Labels.returned] + changes.map(\.description)
            case .completed where changes.isEmpty: return [Labels.occurrence]
            default: return changes.isEmpty ? [kind.label] : conflictDetail + changes.map(\.description)
            }
        }
        var detail: String { details.joined(separator: Labels.separator) }

        fileprivate init(id: String, item: PlanItem, kind: Kind, previous: PlanItem? = nil, changes: [Change] = [],
                         scheduleConflict: Bool = false) throws {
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
            self.scheduleConflict = scheduleConflict
            previousLocalDay = scheduleConflict ? previous?.planned : nil
            self.changes = changes
        }
    }

    /// Format dates only as rows are displayed. Day-only legacy reads have
    /// insufficient information to claim a change in time of day.
    fileprivate enum Change: Sendable, Equatable {
        case label(Field)
        case text(Field, from: String, to: String)
        case tags(from: [PlanFacet], to: [PlanFacet])
        case note(Field, String)
        case status(PlanStatus, PlanStatus)
        case date(Field, from: Date?, to: Date?, exact: Bool = true)

        var field: Field {
            switch self {
            case .label(let field), .date(let field, _, _, _), .text(let field, _, _), .note(let field, _): field
            case .tags: .tags
            case .status: .status
            }
        }

        var description: String {
            if case let .note(_, text) = self { return field.label + Labels.space + text }
            if case let .text(_, from, to) = self {
                return field.label + Labels.space + from + Labels.arrow + to
            }
            if case let .tags(from, to) = self {
                // Do not expand every path of a large batch until the row opens.
                func names(_ tags: [PlanFacet]) -> String {
                    tags.isEmpty ? Labels.unset : tags.map(\.fullName).joined(separator: Labels.tagSeparator)
                }
                let old = names(from), new = names(to)
                let changedIdentity = Set(from.map(\.fullName)) == Set(to.map(\.fullName))
                let hint = changedIdentity ? Labels.separator + Labels.sameTagName : ""
                return field.label + Labels.space + old + Labels.arrow + new + hint
            }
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
            let changes = try compare(id: id, old: old, new: item, before: beforeCatalog, after: afterCatalog,
                                      prior: prior, current: current)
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
            let conflict = try changes.contains { $0.field == .planned } &&
                conflictingDays(id: id, old: old, new: item, before: beforeCatalog, after: afterCatalog)
            append(try Row(id: id, item: item, kind: kind, previous: old, changes: changes,
                           scheduleConflict: conflict))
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

    // A different time on the same day does not replace a local day override.
    // Compare the pre-merge value, since the merge may already have replaced it.
    private static func conflictingDays(id: String, old: PlanItem, new: PlanItem,
                                       before: OmniCatalog?, after: OmniCatalog?) throws -> Bool {
        guard !old.missing, !new.missing, old.id == new.id, old.reviewIdentity == new.reviewIdentity,
              old.planned != old.remotePlan, ExistingTaskLink.isCurrent(id, catalog: before),
              ExistingTaskLink.isCurrent(id, catalog: after) else { return false }
        for date in [old.planned, old.remotePlan, new.remotePlan] { try PlanPolicy.validateDate(date) }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = .current
        for day in [old.planned, old.remotePlan, new.remotePlan].compactMap({ $0 }) {
            guard calendar.startOfDay(for: day) == day else { return false }
        }
        // A legacy reader may have lacked the property entirely. Absence
        // needs positive evidence. A stored day alone can still prove a date.
        func known(_ day: Date?, in catalog: OmniCatalog?) throws -> Bool {
            guard catalog?.capabilities?.planned != false else { return false }
            guard let day else { return catalog?.plannedDates != nil && catalog?.capabilities?.planned == true }
            guard let instant = catalog?.plannedDates?[id] else { return true }
            try PlanPolicy.validateDate(instant)
            return calendar.isDate(day, inSameDayAs: instant)
        }
        guard try known(old.remotePlan, in: before), try known(new.remotePlan, in: after) else { return false }
        let baseline = old.remotePlan.map(calendar.startOfDay)
        let local = old.planned.map(calendar.startOfDay)
        let remote = new.remotePlan.map(calendar.startOfDay)
        return local != baseline && remote != baseline && local != remote
    }

    private static func compare(id: String, old: PlanItem, new: PlanItem,
                                before: OmniCatalog?, after: OmniCatalog?, prior: Index, current: Index) throws -> [Change] {
        var changes = [Change]()
        let exact = !old.missing && before?.plannedDates != nil && after?.plannedDates != nil
        let from = exact ? before?.plannedDates?[id] : old.remotePlan
        let to = exact ? after?.plannedDates?[id] : new.remotePlan
        if from != to, before?.capabilities?.planned != false, after?.capabilities?.planned != false {
            changes.append(.date(.planned, from: from, to: to, exact: exact))
        }
        if old.due != new.due { changes.append(.date(.due, from: old.due, to: new.due)) }
        if old.status != new.status { changes.append(.status(old.status, new.status)) }
        if old.completed != new.completed {
            changes.append(.date(.completed, from: old.completed, to: new.completed))
        }
        if old.title != new.title { changes.append(.label(.title)) }
        if old.project != new.project {
            try old.project?.validate()
            try new.project?.validate()
            if old.project?.id != new.project?.id, old.project?.fullName == new.project?.fullName {
                changes.append(.note(.project, Labels.sameProjectName))
            } else { changes.append(.label(.project)) }
        }
        if old.tags != new.tags {
            for tags in [old.tags, new.tags] {
                guard Set(tags.map(\.id)).count == tags.count else { throw PlanArchivePolicy.invalidSync }
                for tag in tags { try tag.validate() }
            }
            if Set(old.tags) != Set(new.tags) { changes.append(.tags(from: old.tags, to: new.tags)) }
        }
        // An older reader or an absent task has no comparable parent or rule.
        if !old.missing, let before, let after {
            if before.parents[id] != after.parents[id] {
                let from = try prior.parentTitle(before.parents[id], child: id)
                let to = try current.parentTitle(after.parents[id], child: id)
                if let from, from == to { changes.append(.note(.parent, from + Labels.separator + Labels.sameParentName)) }
                else { changes.append(.text(.parent, from: from ?? Labels.unset, to: to ?? Labels.unset)) }
            }
            if let a = before.completionStates?[id], let b = after.completionStates?[id],
               a.repeating != b.repeating || a.recurrence != b.recurrence || a.past != b.past {
                try a.validate()
                try b.validate()
                changes.append(.text(.recurrence, from: rule(a), to: rule(b)))
            }
            if let a = before.taskMeta?[id], let b = after.taskMeta?[id], a != b {
                try a.validate()
                try b.validate()
                if a.flagged != b.flagged { changes.append(toggle(.flagged, a.flagged, b.flagged)) }
                if a.estimatedMinutes != b.estimatedMinutes {
                    changes.append(.text(.estimatedMinutes, from: a.estimatedMinutes.map(PlanTimeModel.formatMinutes) ?? Labels.unset,
                                         to: b.estimatedMinutes.map(PlanTimeModel.formatMinutes) ?? Labels.unset))
                }
                if a.deferDate != b.deferDate, before.capabilities?.deferred != false, after.capabilities?.deferred != false {
                    changes.append(.date(.deferDate, from: a.deferDate, to: b.deferDate))
                }
                if a.sequential != b.sequential, before.capabilities?.sequential != false,
                   after.capabilities?.sequential != false {
                    changes.append(.text(.sequential, from: a.sequential ? Labels.serial : Labels.parallel,
                                         to: b.sequential ? Labels.serial : Labels.parallel))
                }
                if let was = a.completedByChildren, let now = b.completedByChildren, was != now,
                   before.capabilities?.autoComplete != false, after.capabilities?.autoComplete != false {
                    changes.append(toggle(.completedByChildren, was, now))
                }
            }
        }
        return changes
    }

    private static func toggle(_ field: Field, _ before: Bool, _ after: Bool) -> Change {
        .text(field, from: before ? Labels.enabled : Labels.disabled, to: after ? Labels.enabled : Labels.disabled)
    }

    private static func rule(_ state: OmniCatalog.CompletionState) -> String {
        let text = state.recurrence?.summary ?? (state.repeating ? Labels.externalRule : Labels.unset)
        return state.past ? Labels.history + Labels.separator + text : text
    }

    // PlanStore has already validated the complete archive and catalog. Build
    // bounded indexes in source order without re-walking local notes or moves.
    private struct Index {
        let items: [PlanItem]
        private var offsets = [String: Int]()
        private(set) var order = [String]()
        private(set) var live = Int.zero
        subscript(_ id: String) -> PlanItem? { offsets[id].map { items[$0] } }

        func parentTitle(_ parent: String?, child: String) throws -> String? {
            guard let parent else { return nil }
            guard parent != child, let item = self[parent], !item.missing else { throw PlanArchivePolicy.invalidSync }
            try PlanPolicy.check(item.title, Field.parent.label, limit: PlanPolicy.maxTitle)
            return item.title
        }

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
