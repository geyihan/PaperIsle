import Foundation
import IsleCore

struct PeriodPage: Sendable {
    private enum Format {
        static func selectedFolders(_ count: Int) -> String { "已选目录 \(count) 个" }
    }

    let context: ReportContext
    let items: [PlanItem]
    let parents: Set<UUID>
    let facts: ReportFacts
    let months: [ReportFacts]
    let trends: [CustomerTrend]
    let scope: String
    private(set) var pickerPaths = [String: String]()
    private(set) var customerByProject = [String: String]()
    private(set) var insights: WeekInsights?

    init(review: WeekInsights, context: ReportContext) throws {
        try context.validate()
        guard context.kind == .retrospective, context.date == review.facts.period.start,
              context.zone == review.facts.period.calendar.timeZone.identifier else { throw ReportPolicy.stale }
        self.context = context
        items = []
        parents = []
        facts = review.facts
        months = []
        trends = []
        scope = ReviewUI.scope
        insights = review
    }

    init(index: OmniTodayIndex, context: ReportContext, now: Date) throws {
        try context.validate()
        guard let unit = context.kind.periodUnit,
              unit == .month || unit == .quarter,
              let zone = TimeZone(identifier: context.zone)
        else { throw PlanPolicy.invalid }

        let period = try ReportPeriod(unit: unit, focus: context.date, now: now, zone: zone)
        var items = [PlanItem]()
        var parents = Set<UUID>()
        let selected = try index.visitReportRows(filter: context.filter, reportFolders: context.folders) { item, hasChildren in
            items.append(item)
            if hasChildren { parents.insert(item.id) }
        }

        // Only approved short names leave the picker. Disambiguate names
        // within this selection, never using IDs or the enclosing folder path.
        let customers = context.folders ?? context.filter.folderID.map { Set([$0]) } ?? []
        let leaves = index.folders.folders.filter { customers.contains($0.id) }
        guard leaves.count == customers.count else { throw OmniFolderIndex.unavailable }
        let byName = Dictionary(grouping: leaves, by: \.name).mapValues { $0.map(\.id) }
        let suffixes = try PlanProjectLabels.distinguish(byName)
        let labels = Dictionary(uniqueKeysWithValues: leaves.map { ($0.id, $0.name + (suffixes[$0.id] ?? "")) })
        let selectedScope = try WorkDay.scope(for: context.filter, in: selected, exportFolders: labels)
        let scope: String
        if let folders = context.folders {
            scope = [context.filter.sources.label, Format.selectedFolders(folders.count), selectedScope]
                .joined(separator: PlanReport.Format.separator)
        } else if context.filter.folderID == nil {
            scope = [context.filter.sources.label, selectedScope]
                .joined(separator: PlanReport.Format.separator)
        } else {
            scope = selectedScope
        }

        let facts = try ReportFacts(period: period, items: items, parents: parents)
        var months = [ReportFacts]()
        if unit == .quarter {
            months.reserveCapacity(ReportPeriod.Unit.quarterMonths)
            for offset in 0..<ReportPeriod.Unit.quarterMonths {
                try Task.checkCancellation()
                guard let monthDate = period.calendar.date(byAdding: .month, value: offset, to: period.start) else {
                    throw PlanPolicy.invalid
                }
                let monthStart = period.calendar.startOfDay(for: monthDate)
                guard monthStart <= now else { break }
                let monthPeriod = try ReportPeriod(unit: .month, focus: monthStart, now: now, zone: zone)
                months.append(try ReportFacts(period: monthPeriod, items: items, parents: parents))
            }
        }

        let completedProjects = Set(facts.completed.compactMap { $0.project?.id })
        pickerPaths = index.folders.projectNames.filter { completedProjects.contains($0.key) }
        if !customers.isEmpty {
            let owners = try selected.reportOwners ?? index.folders.reportOwners(in: customers)
            customerByProject = owners.compactMapValues { labels[$0] }
            trends = try CustomerTrend.build(period: period, items: items, parents: parents,
                                             labels: labels, owners: owners)
        } else {
            trends = []
        }
        self.context = context
        self.items = items
        self.parents = parents
        self.facts = facts
        self.months = months
        self.scope = scope
    }
}
