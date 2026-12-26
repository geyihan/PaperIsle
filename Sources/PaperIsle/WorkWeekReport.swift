import Foundation
import IsleCore

struct WorkWeekDraft: Codable, Equatable, Sendable {
    var start: Date
    var includeOverdue = false
    var includeUpcoming = false
    var includeNames = false
    var includeLinks = false
    var includeOpenFocus = false
    var summary = ""
    // nil keeps the original filter. An explicit folder selection cannot be empty.
    var reportFolders: Set<String>?
    // nil shows all deliveries. An empty set deliberately hides every detail.
    var highlights: Set<UUID>?

    struct Edits {
        let summary: String
        let highlights: Set<UUID>?
    }

    var edits: Edits { Edits(summary: summary, highlights: highlights) }

    func needsConfirmation(saved: Edits?) -> Bool {
        let changedSummary = !summary.clean.isEmpty && !summary.utf8.elementsEqual((saved?.summary ?? "").utf8)
        return changedSummary || (highlights != nil && highlights != saved?.highlights)
    }
}

/// The completion list and the scheduled-work ratio use different dates.
/// Render both the report and its writing material from the same selected rows.
struct WorkWeekReport: Sendable {
    let week: WorkWeek
    var documents: [EntryKey: WorkDayReport.DocumentReference] = [:]
    static let summaryLimit = PlanPolicy.maxNote
    var customerCount: Int { week.groups.lazy.filter { $0.id != nil }.count }
    var projectCount: Int {
        week.groups.reduce(.zero) { $0 + $1.projects.lazy.filter { $0.id != nil }.count }
    }
    var extraCount: Int { week.completed.lazy.filter(\.extra).count }

    private typealias Format = PlanReport.Format
    private enum Section: Equatable { case completed, overdue(alsoUpcoming: Bool), upcoming }

    private enum Copy {
        static let title = "工作周报", range = " 至 ", scope = "周报范围"
        static let summary = "工作总结", focus = "本周重点进展", completed = "本周实际完成", temporary = "临时"
        static let customer = "客户", project = "项目", other = "其他工作"
        static let overdue = "逾期任务", upcoming = "下周待办"
        static let due = "截止 ", planned = "计划 ", task = "任务名"
        static let noPlan = "本周暂无计划内任务"
        static let hardBreak = "  \n"
        static let empty = Problem("当前范围内没有可生成周报的内容。可填写工作总结或勾选有任务的附加项。")
        static let large = Problem("工作周报超过 \(Policy.maxNote) 字，请精选成果、缩小筛选范围或减少附加内容。")
        static func highlights(_ count: Int, of total: Int) -> String {
            "成果精选 · 列出 \(count) / \(total) 项"
        }

        static func totals(actual: Int, customers: Int, projects: Int, extra: Int) -> String {
            ["实际完成 \(actual) 项", "涉及 \(customers) 个客户", "涉及 \(projects) 个项目", "临时完成 \(extra) 项"]
                .joined(separator: Format.separator)
        }

        static func distribution(_ week: WorkWeek) -> String {
            let own = week.completed.count - week.carried - week.unscheduled
            return ["实际完成中，本周排期 \(own) 项", "跨周完成 \(week.carried) 项", "未排期完成 \(week.unscheduled) 项"]
                .joined(separator: Format.separator)
        }

        static func plan(_ stats: PlanStats) -> String {
            let progress = stats.total == .zero ? noPlan : "本周计划内完成 \(stats.finished)/\(stats.total) 项"
            return progress + Format.separator + "计划完成率 \(stats.rate)"
        }

        static func count(_ name: String, _ value: Int) -> String { name + Format.separator + "\(value) 项" }
        static func overlap(_ count: Int) -> String { "其中 \(count) 项已在逾期任务中列出，下方不再重复。" }
        static func number(_ kind: String, _ position: Int) -> String { kind + Format.space + String(position) }
    }

    /// Assign numbers in first-visible order across sections. Hidden tasks
    /// cannot affect the numbering or reveal their existence through gaps.
    private struct Labels {
        let includeNames: Bool
        private var customers = [String: String]()
        private var projects = [String: String]()

        init(includeNames: Bool) { self.includeNames = includeNames }

        mutating func customer(_ owner: WorkWeek.Owner?) -> String {
            guard let owner else { return Copy.other }
            return Self.label(owner.id, owner.name, kind: Copy.customer, named: includeNames, labels: &customers)
        }

        mutating func project(_ facet: PlanFacet?) -> String {
            guard let facet else { return OmniSyncUI.inbox }
            return Self.label(facet.id, facet.name, kind: Copy.project, named: includeNames, labels: &projects)
        }

        private static func label(_ id: String, _ name: String, kind: String, named: Bool,
                                  labels: inout [String: String]) -> String {
            if let label = labels[id] { return label }
            let number = Copy.number(kind, labels.count + PlanArchivePolicy.firstPosition)
            let value = named ? number + Format.separator + name : number
            labels[id] = value
            return value
        }
    }

    /// Only the Markdown path sees the full filter label. Escape external
    /// text at its insertion site while keeping generated dates readable.
    private struct Output {
        let writing: Bool
        var report = PlanReport.Writer(overflow: Copy.large)
        var material = ReportWritingMaterial()
        var labels: Labels
        private var inList = false

        init(writing: Bool, draft: WorkWeekDraft) {
            self.writing = writing
            labels = Labels(includeNames: !writing || draft.includeNames)
        }

        func literal(_ text: String) -> String {
            writing ? text : ClippingMarkdown.literal(text)
        }

        mutating func append(_ text: String, as style: MarkdownFormat? = nil) throws {
            try Task.checkCancellation()
            if writing {
                try material.append(text)
            } else {
                let divider = inList && style == .list ? Format.newline : Format.paragraph
                try report.append(divider + (style?.rawValue ?? "") + text)
                inList = style == .list
            }
        }
    }

    static func validateSummary(_ value: String) throws {
        try PlanPolicy.check(value, Copy.summary, limit: summaryLimit, lines: true, empty: true)
    }

    private func includesFocus(id: UUID, isDone: Bool, in draft: WorkWeekDraft) -> Bool {
        isDone ? (draft.highlights ?? week.completedIDs).contains(id) : draft.includeOpenFocus
    }

    private func hasContent(_ draft: WorkWeekDraft, hasFocus: Bool) -> Bool {
        draft.start == week.start && draft.reportFolders == week.reportFolders &&
            (!week.completed.isEmpty || week.stats.total > .zero || hasFocus ||
            !draft.summary.clean.isEmpty || (draft.includeOverdue && !week.overdue.isEmpty) ||
            (draft.includeUpcoming && !week.upcoming.isEmpty))
    }

    func hasContent(_ draft: WorkWeekDraft) -> Bool {
        let hasFocus = week.weeklyFocus.contains {
            includesFocus(id: $0.id, isDone: $0.status == .done, in: draft)
        }
        return hasContent(draft, hasFocus: hasFocus)
    }

    func make(_ original: WorkWeekDraft, layout: ReportLayout? = nil) throws -> PlanReport {
        var draft = original
        if let layout {
            draft.includeLinks = draft.includeLinks && layout.contains(.materials)
            draft.includeOverdue = draft.includeOverdue && layout.contains(.overdue)
            draft.includeUpcoming = draft.includeUpcoming && layout.contains(.next)
        }
        var output = Output(writing: false, draft: draft)
        output.report = PlanReport.Writer(overflow: Copy.large, layout: layout)
        let title = try render(draft, to: &output, layout: layout)
        return try output.report.finish(title: title)
    }

    func writingMaterial(_ draft: WorkWeekDraft) throws -> String {
        var output = Output(writing: true, draft: draft)
        _ = try render(draft, to: &output)
        return try output.material.finish()
    }

    private func render(_ draft: WorkWeekDraft, to output: inout Output, layout: ReportLayout? = nil) throws -> String {
        let custom = layout != nil
        let showResults = layout?.contains(.results) != false
        try Task.checkCancellation()
        try Self.validateSummary(draft.summary)
        try WeekPolicy.validate(draft.start)
        guard draft.start == week.start, draft.reportFolders == week.reportFolders,
              WeekPolicy.shift(week.start, by: WeekPolicy.next) == week.end,
              let last = WeekPolicy.calendar.date(byAdding: .day, value: WeekPolicy.prior, to: week.end)
        else { throw Format.stale }
        let groups = try week.highlightedGroups(draft.highlights)
        let focus = week.weeklyFocus.filter {
            includesFocus(id: $0.id, isDone: $0.status == .done, in: draft)
        }
        guard hasContent(draft, hasFocus: !focus.isEmpty) else { throw Copy.empty }
        let title = Copy.title + Format.separator + Format.date(week.start) + Copy.range + Format.date(last)
        if output.writing {
            try output.append(title)
        } else {
            try PlanPolicy.check(week.scope, Copy.scope, limit: Format.maxCustomer)
            if custom { try output.append(title) }
            try output.append(output.literal(week.scope))
        }
        try output.append(Copy.totals(actual: week.completed.count, customers: customerCount,
                                      projects: projectCount, extra: extraCount))
        try output.append(Copy.distribution(week))
        try output.append(Copy.plan(week.stats))
        if !draft.summary.clean.isEmpty {
            output.report.begin(.summary)
            if !custom { try output.append(Copy.summary, as: .section) }
            let lines = draft.summary.clean.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            try output.append(lines.map { output.literal(String($0)) }
                .joined(separator: output.writing ? Format.newline : Copy.hardBreak))
        }
        output.report.begin(.results)
        if showResults && !focus.isEmpty {
            try output.append(Copy.focus, as: custom ? .subsection : .section)
            for item in focus {
                try PlanPolicy.check(item.title, Copy.task, limit: PlanPolicy.maxTitle)
                let line = [item.status.label, output.literal(item.title)].joined(separator: Format.separator)
                try output.append(line, as: .list)
            }
        }
        if !week.completed.isEmpty {
            if showResults {
                let total = week.completed.count
                let count = draft.highlights?.count ?? total
                let heading = count == total ? Copy.completed : Copy.highlights(count, of: total)
                try output.append(heading, as: groups.isEmpty ? nil : (custom ? .subsection : .section))
                try completed(groups, to: &output)
            }
            if draft.includeLinks && !output.writing {
                output.report.begin(.materials)
                var emitted = Set<EntryKey>()
                for group in groups {
                    for project in group.projects {
                        for item in project.items {
                            for key in item.documentKeys where emitted.insert(key).inserted {
                                guard let reference = documents[key] else { continue }
                                try output.append(WorkDayReport.documentLink(reference, key: key))
                            }
                        }
                    }
                }
            }
        }
        // Keep both dates on the one visible row only when both sections
        // were requested. An overdue-only report never reveals next week's plan.
        let overlap = draft.includeOverdue && draft.includeUpcoming
            ? Set(week.overdue.map(\.id)).intersection(week.upcoming.map(\.id)) : []
        if draft.includeOverdue {
            output.report.begin(.overdue)
            try output.append(Copy.count(Copy.overdue, week.overdue.count), as: custom ? nil : .section)
            for item in week.overdue {
                try write(item, section: .overdue(alsoUpcoming: overlap.contains(item.id)), to: &output)
            }
        }
        if draft.includeUpcoming {
            output.report.begin(.next)
            try output.append(Copy.count(Copy.upcoming, week.upcoming.count), as: custom ? nil : .section)
            if !overlap.isEmpty { try output.append(Copy.overlap(overlap.count)) }
            for item in week.upcoming where !overlap.contains(item.id) {
                try write(item, section: .upcoming, to: &output)
            }
        }
        return title
    }

    private func completed(_ groups: [WorkWeek.Customer], to output: inout Output) throws {
        for customer in groups {
            let name = output.labels.customer(customer.owner)
            try output.append(Copy.count(output.literal(name), customer.count), as: .subsection)
            for project in customer.projects {
                let label = output.labels.project(project.facet)
                try output.append(Copy.count(output.literal(label), project.items.count))
                for item in project.items { try write(item, section: .completed, to: &output) }
            }
        }
    }

    private func write(_ item: PlanItem, section: Section, to output: inout Output) throws {
        try Task.checkCancellation()
        try PlanPolicy.check(item.title, Copy.task, limit: PlanPolicy.maxTitle)
        guard !item.missing, week.filter.sources.includes(item.origin) else { throw Format.stale }
        var fields = [String]()
        switch section {
        case .completed:
            guard item.status == .done, let date = item.completed, date >= week.start, date < week.end
            else { throw Format.stale }
            fields.append(Format.date(date))
        case .overdue(let alsoUpcoming):
            guard let due = item.due else { throw Format.stale }
            fields.append(Copy.due + Format.date(due, time: true))
            if alsoUpcoming, let date = item.planned { fields.append(Copy.planned + Format.date(date)) }
        case .upcoming:
            guard let date = item.planned else { throw Format.stale }
            fields.append(Copy.planned + Format.date(date))
        }
        if section != .completed {
            let name = output.labels.customer(week.customer(for: item))
            let project = output.labels.project(item.project)
            fields += [output.literal(name), output.literal(project)]
        }
        if week.filter.sources == .all { fields.append(item.origin.label) }
        fields.append(output.literal(item.title))
        if item.extra { fields.append(Copy.temporary) }
        try output.append(fields.joined(separator: Format.separator), as: .list)
    }
}
