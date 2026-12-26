import Foundation
import IsleCore

extension ActionPreferences.Values {
    enum Selection { case focus, ignore, remove }
    mutating func choose(_ choice: Selection, item: PlanItem, now: Date) throws {
        if !current(on: now) { focus.removeAll(); ignored.removeAll() }
        date = PlanPolicy.calendar.startOfDay(for: now)
        let id = item.reviewIdentity
        focus.remove(id)
        ignored.remove(id)
        switch choice {
        case .focus:
            guard focus.count < ActionRules.Limits.count.upperBound else {
                throw Problem("今日焦点已满，请先移除一项。")
            }
            focus.insert(id)
        case .ignore: ignored.insert(id)
        case .remove: break
        }
        try validate()
    }
    func current(on now: Date) -> Bool {
        date == PlanPolicy.calendar.startOfDay(for: now)
    }
}

struct DailyRecommendations: Sendable {
    private enum Weight {
        static let urgent = 35, momentum = 20, age = 15, churn = 15, activity = 15
        static let reasonCount = 2, scale = PlanPolicy.percent
    }
    struct Pick: Identifiable, Sendable {
        let item: PlanItem
        let score: Int
        let reasons: [String]
        let focused: Bool
        var id: UUID { item.id }
    }
    let picks: [Pick]

    struct Updates: Sendable {
        var known = Set<EntryKey>()
        var recent = Set<EntryKey>()

        init(snapshot: ActionSnapshot, selected: Set<UUID>, documents: [String:[EntryKey]],
             shelves: [Shelf], indexes: [UUID:LibraryIndex]) throws {
            guard let cutoff = PlanPolicy.calendar.date(byAdding: .hour, value: -ActionRules.Limits.hours, to: snapshot.now)
            else { throw PlanPolicy.invalid }
            let mounted = Dictionary(shelves.map { ($0.id, $0.library) }, uniquingKeysWith: { a, _ in a })
            var projects = Set<String>(), checked = Set<EntryKey>()
            func inspect(_ keys: [EntryKey]) {
                for key in keys where checked.insert(key).inserted {
                    guard let library = mounted[key.library],
                          let doc = indexes[key.library]?.document(key.document, in: library),
                          doc.modified <= snapshot.now else { continue }
                    known.insert(key)
                    if doc.modified >= cutoff { recent.insert(key) }
                }
            }
            for id in selected {
                try Task.checkCancellation()
                guard let action = snapshot.actions[id], action.state == .ready else { continue }
                inspect(action.item.documentKeys)
                if let project = action.item.project?.id, projects.insert(project).inserted {
                    inspect(documents[project] ?? [])
                }
            }
        }
    }

    init(snapshot: ActionSnapshot, selected: Set<UUID>, values: ActionPreferences.Values,
         recent: Set<EntryKey> = [], known: Set<EntryKey> = [], documents: [String:[EntryKey]] = [:],
         dependencies: [PlanDependency] = [], items: [PlanItem] = []) throws {
        try values.validate()
        let now = snapshot.now, calendar = PlanPolicy.calendar
        let today = values.current(on: now)
        guard let soon = calendar.date(byAdding: .hour, value: ActionRules.Limits.hours, to: now),
              let week = calendar.date(byAdding: .day, value: -ActionRules.Limits.recent, to: now),
              let old = calendar.date(byAdding: .day, value: -snapshot.rules.backlog, to: now)
        else { throw PlanPolicy.invalid }
        let completed = Set(items.compactMap { item -> UUID? in
            guard selected.contains(item.id), item.status == .done, !item.missing, let date = item.completed, (week...now).contains(date)
            else { return nil }
            return item.id
        })
        let unlocked = Set(dependencies.filter { completed.contains($0.predecessorID) }.map(\.successorID))
        var active = Set<String>(), accessible = Set<String>()
        for (id, keys) in documents where snapshot.projects[id] != nil {
            try Task.checkCancellation()
            if !recent.isDisjoint(with: keys) { active.insert(id) }
            if !known.isDisjoint(with: keys) { accessible.insert(id) }
        }
        var best = [Pick]()
        let maximum = ActionRules.Limits.count.upperBound
        for id in snapshot.ordered where selected.contains(id) {
            try Task.checkCancellation()
            guard let action = snapshot.actions[id], action.state == .ready else { continue }
            let item = action.item, identity = item.reviewIdentity
            guard !today || !values.ignored.contains(identity) else { continue }
            let project = item.project.flatMap { snapshot.projects[$0.id] }
            let focused = today && values.focus.contains(identity)
            var score = 0, possible = 0, reasons = [String]()
            func signal(_ points: Int, _ reason: String?, known: Bool = true) {
                guard known else { return }
                possible += points
                if let reason { score += points; reasons.append(reason) }
            }
            var urgency: String?
            if let due = action.due, due <= soon {
                urgency = due < now ? "已逾期" : calendar.isDate(due, inSameDayAs: now) ? "今日截止" : "近期截止"
            } else if action.flagged { urgency = "已加旗标" }
            signal(Weight.urgent, urgency)
            var progress: String?
            if unlocked.contains(id) { progress = "前置任务近期完成" }
            else if action.next { progress = "下一步行动" }
            else if project?.available == [id] { progress = "项目唯一可执行任务" }
            else if let date = project?.latest, (week...now).contains(date) { progress = "项目近期有进展" }
            else if let date = item.planned, calendar.isDate(date, inSameDayAs: now) { progress = "今日计划" }
            signal(Weight.momentum, progress)
            let last = [action.modified, action.added, item.moves.last?.at].compactMap { $0 }.max()
            signal(Weight.age, last.map { $0 <= old } == true ? "长期无更新" : nil, known: last != nil)
            signal(Weight.churn, action.moves >= ActionRules.Limits.promptMoves ? "改期 \(action.moves) 次" : nil)
            let touched = !recent.isDisjoint(with: item.documentKeys) || item.project.map { active.contains($0.id) } == true
            let observed = touched || !known.isDisjoint(with: item.documentKeys) ||
                item.project.map { accessible.contains($0.id) } == true
            signal(Weight.activity, touched ? "关联资料近期更新" : nil, known: observed)
            if focused { reasons.insert("今日焦点", at: .zero) }
            guard !reasons.isEmpty else { continue }
            let pick = Pick(item: item, score: score * Weight.scale / possible,
                            reasons: Array(reasons.prefix(Weight.reasonCount)), focused: focused)
            // Insert after ties to keep the validated source order. K is bounded.
            let position = best.firstIndex { other in
                focused != other.focused ? focused : pick.score > other.score
            } ?? best.endIndex
            if position < maximum {
                best.insert(pick, at: position)
                if best.count > maximum { best.removeLast() }
            }
        }
        picks = best
    }
}
