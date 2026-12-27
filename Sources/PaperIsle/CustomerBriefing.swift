import Foundation
import IsleCore
import OSLog

/// A read-only briefing for a resolved customer. Only completed work has a
/// lower time bound. Open tasks are facts about the snapshot, even if old or
/// unscheduled. The risk sections are subsets, never additional work.
struct CustomerBriefing: Sendable {
    enum Limits {
        static let rows = 12
        static let agenda = 5
    }

    enum Kind: String, CaseIterable, Sendable {
        case completed = "期间成果"
        case pending = "当前待办"
        case waiting = "等待事项"
        case overdue = "已逾期"
        case stalled = "停滞项目"
        case agenda = "建议议题"
    }

    fileprivate enum Evidence: String, Sendable {
        case completed = "完成"
        case historical = "历史实例完成"
        case deadline = "截止"
        case effective = "有效截止"
        case planned = "计划"
        case inherited = "随上级计划"
        case deferred = "推迟至"
        case observed = "状态核对"
        case opened = "项目创建"
        case latest = "项目最近完成"
    }

    struct Row: Identifiable, Sendable {
        let item: PlanItem
        let title: String
        let project: String
        let date: Date
        fileprivate let evidence: Evidence
        fileprivate let showTime: Bool
        var id: UUID { item.id }
        var isHistorical: Bool { evidence == .historical }
        var dateLabel: String { evidence.rawValue }
        private var stamp: String {
            dateLabel + PlanReport.Format.space + PlanReport.Format.date(date, time: showTime)
        }
        var context: String {
            [item.origin.label, project, stamp].joined(separator: PlanReport.Format.separator)
        }
        var source: String {
            [item.origin.label, project, item.title, stamp].joined(separator: PlanReport.Format.separator)
        }

        fileprivate init(_ item: PlanItem, project: String, date: Date, evidence: Evidence,
                         showTime: Bool = true, title: String? = nil) {
            self.item = item
            self.project = project
            self.date = date
            self.evidence = evidence
            self.showTime = showTime
            self.title = title ?? item.title
        }

        func replacingTitle(_ value: String) -> Self {
            Self(item, project: project, date: date, evidence: evidence, showTime: showTime, title: value)
        }
    }

    struct Section: Identifiable, Sendable {
        let kind: Kind
        let rows: [Row]
        let total: Int
        var id: Kind { kind }
        var title: String { kind.rawValue }
        var omitted: Int { total - rows.count }

        fileprivate init(_ kind: Kind, _ rows: [Row], limited: Bool = false) {
            self.kind = kind
            total = rows.count
            let limit = kind == .agenda ? Limits.agenda : Limits.rows
            self.rows = limited ? Array(rows.prefix(limit)) : rows
        }
    }

    private enum Labels {
        static let future = Problem("简报起始日不能晚于今天。")
        static let pending = "待办包含等待和逾期事项。没有计划或截止时间时，状态核对时间为简报生成时间。"
        static let waiting = "等待按已配置的 OmniFocus 等待标签识别，回复情况需另行核对。"
        static let noTag = "尚未设置 OmniFocus 等待标签，无法识别等待事项。"
        static let unavailableTag = "无法确认原 OmniFocus 等待标签仍可用，无法识别等待事项。"
        static func stalled(_ days: Int) -> String {
            "停滞按整个项目连续 \(days) 天没有完成记录判断。每个项目列出一项当前待办供核对。"
        }
        static func unverified(_ count: Int) -> String {
            "另有 \(count) 项完成时间缺失或晚于简报生成时间，未计入成果。"
        }
        static func omitted(_ section: Section) -> String {
            "\(section.title)共 \(section.total) 项，显示前 \(section.rows.count) 项，另有 \(section.omitted) 项未列出。"
        }
    }

    let since: Date
    let now: Date
    let sections: [Section]
    let notices: [String]
    var isEmpty: Bool { sections.allSatisfy { $0.total == .zero } }

    init(scope: BriefingScope, snapshot: ActionSnapshot, since: Date) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(since)
        let start = PlanPolicy.calendar.startOfDay(for: since)
        try PlanPolicy.validateDate(start)
        guard since <= snapshot.now, start <= snapshot.now else { throw Labels.future }
        guard scope.now == snapshot.now, scope.page.rows.count == scope.page.counts[.all],
              scope.projectIDs.allSatisfy({ snapshot.projects[$0] != nil }) else {
            PlanArchivePolicy.log.warning("Rejected mismatched customer briefing snapshots")
            throw PlanArchivePolicy.stale
        }

        var facts = Facts()
        try facts.collect(scope: scope, snapshot: snapshot, start: start)
        let groups = [
            Section(.completed, facts.completed), Section(.pending, facts.pending),
            Section(.waiting, facts.waiting), Section(.overdue, facts.overdue),
            Section(.stalled, facts.stalled)
        ]
        // Choose topics before truncation so a risk near the end of the
        // outline can still become the first item on the agenda.
        let agenda = try CustomerBriefingAgenda.build(from: groups)
        var sections = groups.map { Section($0.kind, $0.rows, limited: true) }
        sections.append(Section(.agenda, agenda, limited: true))
        var notices = [String]()
        if !facts.pending.isEmpty {
            notices.append(Labels.pending)
            if facts.remotePending {
                if let tag = snapshot.rules.waitingTag {
                    notices.append(scope.waitingTagIDs.contains(tag) ? Labels.waiting : Labels.unavailableTag)
                } else { notices.append(Labels.noTag) }
            }
        }
        if !facts.stalled.isEmpty { notices.append(Labels.stalled(snapshot.rules.stalled)) }
        if facts.unverified > .zero { notices.append(Labels.unverified(facts.unverified)) }
        notices += sections.filter { $0.omitted > .zero }.map(Labels.omitted)
        try Task.checkCancellation()
        self.since = start
        self.now = snapshot.now
        self.sections = sections
        self.notices = notices
        PlanArchivePolicy.log.debug("Customer briefing prepared, completed=\(facts.completed.count), pending=\(facts.pending.count), topics=\(agenda.count)")
    }
}

private extension CustomerBriefing {
    struct Facts {
        var completed = [Row]()
        var pending = [Row]()
        var waiting = [Row]()
        var overdue = [Row]()
        var stalled = [Row]()
        var unverified = Int.zero
        var remotePending = false

        mutating func collect(scope: BriefingScope, snapshot: ActionSnapshot, start: Date) throws {
            var identities = Set<UUID>()
            for row in scope.page.rows {
                try Task.checkCancellation()
                let item = row.item
                guard let id = item.project?.id, let name = scope.projectNames[id],
                      let activity = snapshot.projects[id], identities.insert(item.reviewIdentity).inserted
                else { throw PlanArchivePolicy.invalidSync }
                guard scope.activityIDs.contains(item.id), activity.project.status != .dropped else { continue }
                let historical = scope.historicalTaskIDs.contains(item.id)
                // The snapshot has already considered the entire project's
                // visible work. A tag narrows only the displayed evidence.
                if let tag = scope.customer.tagID, !item.tags.contains(where: { $0.id == tag }) { continue }
                switch item.status {
                case .done:
                    guard let date = item.completed, date <= snapshot.now else {
                        unverified += 1
                        continue
                    }
                    if date >= start {
                        completed.append(Row(item, project: name, date: date,
                                             evidence: historical ? .historical : .completed))
                    }
                case .todo, .doing:
                    guard activity.project.status != .done else { continue }
                    guard let action = snapshot.actions[item.id], action.item == item else {
                        PlanArchivePolicy.log.warning("Rejected customer briefing with missing or changed action")
                        throw PlanArchivePolicy.stale
                    }
                    if item.origin == .omniFocus { remotePending = true }
                    if let due = action.due {
                        pending.append(Row(item, project: name, date: due,
                                           evidence: due == item.due ? .deadline : .effective))
                    } else if let schedule = row.schedule {
                        let time = scope.plannedTime(for: item, schedule: schedule)
                        pending.append(Row(item, project: name, date: time ?? schedule.day,
                                           evidence: schedule.inherited ? .inherited : .planned,
                                           showTime: time != nil))
                    } else {
                        pending.append(Row(item, project: name, date: snapshot.now, evidence: .observed))
                    }
                case .cancelled: continue
                }
            }
            try completed.sort {
                try Task.checkCancellation()
                return $0.date > $1.date
            }
            try pending.sort {
                try Task.checkCancellation()
                return $0.precedes($1, at: snapshot.now)
            }
            var visited = Set<String>()
            for row in pending {
                try Task.checkCancellation()
                if row.isOverdue(at: snapshot.now) { overdue.append(row) }
                if let action = snapshot.actions[row.id], action.state == .waiting {
                    if let date = action.deferDate {
                        waiting.append(Row(row.item, project: row.project, date: date, evidence: .deferred))
                    } else { waiting.append(row) }
                }

                // Project health is evaluated once. The first open leaf in
                // priority order is a reference, not a second completion.
                guard let id = row.item.project?.id, visited.insert(id).inserted,
                      let project = snapshot.projects[id],
                      snapshot.health(project).contains(.stalled),
                      let date = [project.latest, project.project.addedAt].compactMap({ $0 }).max()
                else { continue }
                stalled.append(Row(row.item, project: row.project, date: date,
                                   evidence: date == project.latest ? .latest : .opened))
            }
            try stalled.sort {
                try Task.checkCancellation()
                return $0.date < $1.date
            }
        }
    }
}

private extension CustomerBriefing.Row {
    func isOverdue(at now: Date) -> Bool {
        (evidence == .deadline || evidence == .effective) && date < now
    }

    func precedes(_ other: Self, at now: Date) -> Bool {
        if isOverdue(at: now) != other.isOverdue(at: now) { return isOverdue(at: now) }
        let lhs = evidence == .observed ? Date.distantFuture : date
        let rhs = other.evidence == .observed ? Date.distantFuture : other.date
        return lhs < rhs
    }
}
