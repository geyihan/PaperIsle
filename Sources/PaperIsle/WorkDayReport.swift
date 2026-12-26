import Foundation
import IsleCore

struct WorkDayOptions: Codable, Equatable, Sendable {
    var groupByProject = true
    var showTime = true
    var showExtra = true
    var includeLinks = false
    var includeNotes = false
    var includePending = false
    var includeUpcoming = false
    var excludedUpcoming = Set<UUID>()
    var upcomingNote = ""

    fileprivate var manualLines: [String] {
        guard includeUpcoming else { return [] }
        return upcomingNote.split(whereSeparator: \.isNewline).map { String($0).clean }.filter { !$0.isEmpty }
    }
}

/// Build the preview, Markdown and draft from the same filtered snapshot.
/// Never look up other tasks, unsaved documents or the private clipping text.
struct WorkDayReport: Sendable {
    struct DocumentReference: Sendable {
        let title: String
        let url: URL
    }

    let day: WorkDay
    let documents: [EntryKey: DocumentReference]
    let summary: String
    static let summaryLimit = PlanPolicy.maxNote

    private typealias Format = PlanReport.Format
    private typealias Writer = PlanReport.Writer
    private enum Section { case completed, pending, upcoming }

    private enum Copy {
        static let title = "工作日报", summary = "工作总结", completed = "已完成"
        static let overdue = "已逾期", pending = "当日待办", deadline = "截止 "
        static let repeated = "与当日待办或逾期重合的任务已在上方列出。"
        static let endOfDay = "所选日结束时"
        static let upcoming = "下一工作日计划", manual = "补充待办", noPlans = "暂无待办。"
        static let scope = "日报范围", note = "备注", temporary = "临时"
        static let document = "关联文档", open = "[在\(Policy.displayName)中打开]"
        static let continuation = "  \n  ", indent = "  ", hardBreak = "  \n"
        static let namedInbox = "（项目）"
        static let empty = Problem("所选日期和筛选范围内没有实际完成的任务，填写工作总结后可生成日报。")
        static let changed = Problem("下一工作日的待办已变化，请重新核对选择。")
        static let invalidLink = Problem("关联文档链接与当前文档不符，请重新载入或关闭文档链接。")
        static let large = Problem("日报超过 \(Policy.maxNote) 字，请缩小筛选范围或减少附加内容。")
        static let writingLarge = Problem("已完成明细超过写作工具的 \(AppleWritingPolicy.maxInput) 字上限。请缩小日报范围。")

        static func actual(_ count: Int) -> String { "实际完成 \(count) 项" }
        static func temporaryCount(_ items: [PlanItem]) -> String { "临时完成 \(items.lazy.filter(\.extra).count) 项" }

        static func totals(_ items: [PlanItem], options: WorkDayOptions) -> String {
            let projects = Set(items.compactMap { $0.project?.id })
            let inbox = items.lazy.filter { $0.project == nil }.count
            var fields = [actual(items.count), "涉及 \(projects.count) 个项目"]
            if inbox > .zero { fields.append(OmniSyncUI.inbox + " \(inbox) 项") }
            if options.showExtra { fields.append(temporaryCount(items)) }
            return fields.joined(separator: Format.separator)
        }

        static func pendingHint(_ day: WorkDay) -> String {
            let today = PlanPolicy.calendar.isDate(day.date, inSameDayAs: day.opened)
            let cutoff = today ? Format.date(day.opened, time: true) : endOfDay
            return "按当前未完成状态重算。以\(cutoff)为界，截止时间早于该时刻的列为逾期，其余当日截止或计划的列为待办。"
        }

        static func counted(_ title: String, count: Int) -> String {
            title + Format.separator + "\(count) 项"
        }

        static func heading(_ title: String, count: Int) -> String {
            Format.paragraph + MarkdownFormat.section.rawValue + counted(title, count: count)
        }

        static func clock(_ date: Date) -> String {
            let calendar = PlanPolicy.calendar
            return String(format: Format.timePattern, calendar.component(.hour, from: date),
                          calendar.component(.minute, from: date)).clean
        }

        static func text(_ value: String, separator: String = hardBreak) -> String {
            value.clean.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { ClippingMarkdown.literal(String($0)) }.joined(separator: separator)
        }

        static func duplicate(_ position: Int) -> String { "（同名项目 \(position)）" }
    }

    static func validateSummary(_ text: String) throws {
        try PlanPolicy.check(text, Copy.summary, limit: summaryLimit, lines: true, empty: true)
    }

    static func validateUpcomingNote(_ text: String) throws {
        try PlanPolicy.check(text, Copy.upcoming, limit: summaryLimit, lines: true, empty: true)
    }

    /// Use a field allowlist, never the Markdown body. Even an approved
    /// report may contain private notes, library links and customer paths.
    static func writingDetails(day: WorkDay, options: WorkDayOptions) throws -> String {
        guard !day.completed.isEmpty else { throw Copy.empty }
        var text = Copy.actual(day.completed.count)
        var count = text.count
        for item in day.completed {
            let fields = completedFields(item, title: item.title, sources: day.filter.sources, options: options)
            let line = Format.newline + MarkdownFormat.list.rawValue + fields.joined(separator: Format.separator)
            count += line.count
            guard count <= AppleWritingPolicy.maxInput else { throw Copy.writingLarge }
            text += line
        }
        try PlanPolicy.check(text, Copy.completed, limit: AppleWritingPolicy.maxInput, lines: true)
        return text
    }

    private static func completedFields(_ item: PlanItem, title: String, sources: CustomerSources,
                                        options: WorkDayOptions) -> [String] {
        var fields = [String]()
        if options.showTime, let completed = item.completed { fields.append(Copy.clock(completed)) }
        if sources == .all { fields.append(item.origin.label) }
        fields.append(title)
        if options.showExtra, item.extra { fields.append(Copy.temporary) }
        return fields
    }

    /// Share task selection with the preview, but only collect plain text.
    /// Project grouping, document links, task notes and scope stay local.
    func writingMaterial(options: WorkDayOptions) throws -> String {
        try Task.checkCancellation()
        try Self.validateSummary(summary)
        let (hasSummary, upcoming, overlaps) = try selection(options)
        var material = ReportWritingMaterial()
        try material.append(Copy.title + Format.separator + Format.date(day.date))
        var counts = [Copy.actual(day.completed.count)]
        if options.showExtra { counts.append(Copy.temporaryCount(day.completed)) }
        try material.append(counts.joined(separator: Format.separator))
        if hasSummary {
            try material.append(Copy.summary)
            try material.append(summary)
        }
        if !day.completed.isEmpty {
            try material.append(Copy.completed)
            try append(day.completed, section: .completed, options: options, to: &material)
        }
        if options.includePending {
            try material.append(Copy.counted(Copy.overdue, count: day.overdue.count))
            try append(day.overdue, section: .pending, options: options, to: &material)
            try material.append(Copy.counted(Copy.pending, count: day.pending.count))
            try append(day.pending, section: .pending, options: options, to: &material)
        }
        if options.includeUpcoming {
            try material.append(Copy.upcoming + Format.separator + Format.date(day.nextDate))
            if overlaps { try material.append(Copy.repeated) }
            try append(upcoming, section: .upcoming, options: options, to: &material)
            let manual = options.manualLines
            if !manual.isEmpty {
                try material.append(Copy.manual)
                for line in manual { try material.append(line) }
            } else if upcoming.isEmpty && !overlaps {
                try material.append(Copy.noPlans)
            }
        }
        return try material.finish()
    }

    private func append(_ items: [PlanItem], section: Section, options: WorkDayOptions,
                        to material: inout ReportWritingMaterial) throws {
        for item in items {
            try Task.checkCancellation()
            let fields = taskFields(item, title: item.title, section: section, options: options)
            try material.append(fields.joined(separator: Format.separator))
        }
    }

    private func taskFields(_ item: PlanItem, title: String, section: Section, options: WorkDayOptions) -> [String] {
        if section == .completed {
            return Self.completedFields(item, title: title, sources: day.filter.sources, options: options)
        }
        var fields = day.filter.sources == .all ? [item.origin.label, title] : [title]
        if section == .pending, let due = item.due {
            fields.append(Copy.deadline + Format.date(due, time: true))
        }
        if options.showExtra, item.extra { fields.append(Copy.temporary) }
        return fields
    }

    func make(options original: WorkDayOptions, layout: ReportLayout? = nil) throws -> PlanReport {
        try Task.checkCancellation()
        var options = original
        if let layout {
            options.includeLinks = options.includeLinks && layout.contains(.materials)
            options.includePending = options.includePending && layout.contains(.overdue)
            options.includeUpcoming = options.includeUpcoming && layout.contains(.next)
        }
        try Self.validateSummary(summary)
        try PlanPolicy.check(day.scope, Copy.scope, limit: Format.maxCustomer)
        let (hasSummary, upcoming, overlaps) = try selection(options)
        let unfinished = options.includePending ? day.overdue + day.pending : []
        let showResults = layout?.contains(.results) != false
        let visibleResults = showResults ? day.completed : []
        let labels = try projectLabels(visibleResults + unfinished + upcoming)
        var writer = Writer(overflow: Copy.large, layout: layout)
        if layout != nil { try writer.append(Format.date(day.date) + Format.separator) }
        try writer.append(ClippingMarkdown.literal(day.scope))
        try writer.append(Format.paragraph + Copy.totals(day.completed, options: options))
        if hasSummary {
            writer.begin(.summary)
            if layout == nil { try writer.append(Format.paragraph + MarkdownFormat.section.rawValue + Copy.summary) }
            try writer.append(Format.paragraph + Copy.text(summary))
        }
        if showResults && !day.completed.isEmpty {
            writer.begin(.results)
            if layout == nil { try writer.append(Format.paragraph + MarkdownFormat.section.rawValue + Copy.completed) }
            try write(day.completed, section: .completed, labels: labels, options: options, to: &writer)
        } else if options.includeLinks {
            // A materials-only template must not reveal hidden project names or notes.
            writer.begin(.materials)
            var emitted = Set<EntryKey>()
            for item in day.completed {
                try Task.checkCancellation()
                for key in item.documentKeys where emitted.insert(key).inserted {
                    guard let document = documents[key] else { continue }
                    try writer.append(Format.paragraph + Self.documentLink(document, key: key))
                }
            }
        }
        if options.includePending {
            writer.begin(.overdue)
            try writer.append(Copy.heading(Copy.overdue, count: day.overdue.count))
            try writer.append(Format.paragraph + Copy.pendingHint(day))
            try write(day.overdue, section: .pending, labels: labels, options: options, to: &writer)
            try writer.append(Copy.heading(Copy.pending, count: day.pending.count))
            try write(day.pending, section: .pending, labels: labels, options: options, to: &writer)
        }
        if options.includeUpcoming {
            writer.begin(.next)
            try writer.append(Format.paragraph + (layout == nil ? MarkdownFormat.section.rawValue : "") + Copy.upcoming +
                              Format.separator + Format.date(day.nextDate))
            if overlaps { try writer.append(Format.paragraph + Copy.repeated) }
            try write(upcoming, section: .upcoming, labels: labels, options: options, to: &writer)
            let manual = options.manualLines
            if !manual.isEmpty {
                try writer.append(Format.paragraph + Format.subheading + Copy.manual)
                try writer.append(Format.newline)
                for value in manual {
                    try writer.append(Format.newline + MarkdownFormat.list.rawValue + ClippingMarkdown.literal(value))
                }
            } else if upcoming.isEmpty && !overlaps {
                try writer.append(Format.paragraph + Copy.noPlans)
            }
        }
        return try writer.finish(title: Copy.title + Format.separator + Format.date(day.date))
    }

    private func selection(_ options: WorkDayOptions) throws -> (hasSummary: Bool, upcoming: [PlanItem], overlaps: Bool) {
        guard !options.includePending || day.filter.folderID != nil else { throw Format.stale }
        let hasSummary = !summary.clean.isEmpty
        guard hasSummary || !day.completed.isEmpty else { throw Copy.empty }
        guard options.includeUpcoming else { return (hasSummary, [], false) }
        try Self.validateUpcomingNote(options.upcomingNote)
        guard options.excludedUpcoming.count <= day.upcoming.count,
              options.excludedUpcoming.isSubset(of: Set(day.upcoming.map(\.id))) else { throw Copy.changed }
        let upcoming = try day.upcoming.filter {
            try Task.checkCancellation()
            return !options.excludedUpcoming.contains($0.id) &&
                !(options.includePending && day.overlappingUpcoming.contains($0.id))
        }
        let overlaps = options.includePending && !day.overlappingUpcoming.isSubset(of: options.excludedUpcoming)
        return (hasSummary, upcoming, overlaps)
    }

    /// Different project IDs may have identical paths. Number only the visible
    /// collisions, in first-seen order, so neither IDs nor omitted rows leak.
    private func projectLabels(_ items: [PlanItem]) throws -> [String: String] {
        var names = [String: String](), order = [String](), counts = [String: Int]()
        for item in items {
            try Task.checkCancellation()
            guard let project = item.project, names[project.id] == nil else { continue }
            let name = project.fullName
            names[project.id] = name
            order.append(project.id)
            counts[name, default: .zero] += 1
        }
        var positions = [String: Int]()
        for id in order {
            guard let name = names[id] else { throw Format.stale }
            var label = ClippingMarkdown.literal(name)
            if counts[name, default: .zero] > 1 {
                positions[name, default: .zero] += 1
                label += Copy.duplicate(positions[name, default: .zero])
            } else if name == OmniSyncUI.inbox { label += Copy.namedInbox }
            names[id] = label
        }
        return names
    }

    private func write(_ items: [PlanItem], section: Section, labels: [String: String], options: WorkDayOptions,
                       to writer: inout Writer) throws {
        guard !items.isEmpty else { return }
        // First appearance sets group order. Preserve the upstream time order
        // within each project and across all tasks in the ungrouped view.
        var emitted = Set<EntryKey>()
        var groups = [String?: [PlanItem]](), order = [String?]()
        for item in items {
            try Task.checkCancellation()
            let id = options.groupByProject ? item.project?.id : nil
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(item)
        }
        for id in order {
            if options.groupByProject {
                try writer.append(Format.paragraph + Format.subheading + (id.flatMap { labels[$0] } ?? OmniSyncUI.inbox))
            }
            var divider = Format.paragraph
            for item in groups[id] ?? [] {
                try Task.checkCancellation()
                var fields = taskFields(item, title: ClippingMarkdown.literal(item.title),
                                        section: section, options: options)
                if !options.groupByProject { fields.append(item.project.flatMap { labels[$0.id] } ?? OmniSyncUI.inbox) }
                try writer.append(divider + MarkdownFormat.list.rawValue + fields.joined(separator: Format.separator))
                divider = Format.newline
                // A pending task may share a document with an already completed
                // task. The export switches apply only to the completed section.
                guard section == .completed else { continue }
                if options.includeNotes, !item.note.clean.isEmpty {
                    try writer.append(Copy.continuation + Copy.note + Format.separator +
                                      Copy.text(item.note, separator: Copy.continuation))
                }
                if options.includeLinks {
                    writer.begin(.materials)
                    for key in item.documentKeys where emitted.insert(key).inserted {
                        guard let document = documents[key] else { continue }
                        try writer.append(Format.paragraph + Self.documentLink(document, key: key))
                        divider = Format.paragraph
                    }
                    writer.begin(.results)
                }
            }
        }
    }

    static func documentLink(_ reference: DocumentReference, key: EntryKey) throws -> String {
        let url = reference.url
        guard url.baseURL == nil, url.absoluteString == key.link, Desktop.destination(url) == key else {
            throw Copy.invalidLink
        }
        try PlanPolicy.check(reference.title, Copy.document, limit: Policy.maxName)
        // Keep this a standalone paragraph recognized by the native reader.
        let label = Copy.document + Format.separator + ClippingMarkdown.literal(reference.title)
        return Copy.indent + label + Format.separator + Copy.open + "(" + key.link + ")"
    }
}
