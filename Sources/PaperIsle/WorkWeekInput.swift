import Foundation
import IsleCore

/// A single read of the plan backs all week and scope changes in this window.
/// The report never starts a sync or captures a review snapshot.
struct WorkWeekInput: Sendable {
    static let unavailable = Problem("请先在计划中心完整读取 OmniFocus，再生成工作周报。")
    static let invalidWeek = Problem("请选择本周或之前的有效周次。")
    fileprivate let shelves: [Shelf]
    private let items: [PlanItem]
    private let catalog: OmniCatalog
    private let workScope: PlanWorkScope
    private let weeklyFocus: [String: [UUID]]
    private let zone = TimeZone.current
    let version: UUID
    let synced: Date
    let opened: Date
    let start: Date
    let filter: OmniTodayIndex.Filter

    @MainActor init(store: PlanStore, filter: OmniTodayIndex.Filter, shelves: [Shelf] = [], now: Date = .now,
                    reportFolders: Set<String>? = nil) throws {
        guard let catalog = store.catalog, let synced = store.lastSync else { throw Self.unavailable }
        try Self.validate(filter, reportFolders: reportFolders)
        try PlanPolicy.validateDate(synced)
        start = try Self.monday(containing: now, through: now)
        try store.checkRevision(store.generation)
        self.shelves = shelves
        self.items = store.items
        self.catalog = catalog
        self.workScope = store.preferences.workScope
        self.weeklyFocus = store.preferences.weeklyFocus ?? [:]
        self.version = store.generation
        self.synced = synced
        self.opened = now
        self.filter = filter
    }

    static func monday(containing date: Date, through now: Date) throws -> Date {
        try PlanPolicy.validateDate(date)
        try PlanPolicy.validateDate(now)
        let calendar = PlanPolicy.calendar
        guard calendar.startOfDay(for: date) <= now,
              let week = calendar.dateInterval(of: .weekOfYear, for: date) else { throw invalidWeek }
        try WeekPolicy.validate(week.start)
        return week.start
    }

    static func validate(_ filter: OmniTodayIndex.Filter, reportFolders: Set<String>? = nil) throws {
        try WorkWeek.validateFolders(reportFolders, filter: filter)
        try PlanPolicy.checkInput(filter.query, OmniTodayUI.search, limit: PlannerLayout.filterLimit)
        for id in [filter.folderID, filter.projectID, filter.tagID].compactMap({ $0 }) {
            guard TaskLinkPolicy.validID(id) else { throw OmniFolderIndex.unavailable }
        }
        if filter.folderID != nil, filter.project == .inbox { throw OmniFolderIndex.unavailable }
    }

    func load(start: Date, filter: OmniTodayIndex.Filter, reportFolders: Set<String>? = nil) throws -> WorkWeek {
        try Task.checkCancellation()
        try Self.validate(filter, reportFolders: reportFolders)
        try WeekPolicy.validate(start)
        guard zone == TimeZone.current, start <= self.start else { throw Self.invalidWeek }
        return try WorkWeek.make(items: items, catalog: catalog, filter: filter, start: start, now: opened,
                                 workScope: workScope, reportFolders: reportFolders,
                                 focusIDs: weeklyFocus[WeekPolicy.key(start)] ?? [])
    }

    func verifyMounts(page: WorkWeekPage, current: [Shelf]) throws {
        try ReportMaterials.verifyMounts(page.week.completed, original: shelves, current: current)
    }

    /// Keep the full directory out of the writing material and exported files.
    func choices() throws -> (OmniFolderIndex, OmniTodayIndex) {
        try Task.checkCancellation()
        guard zone == TimeZone.current else { throw PlanReport.Format.stale }
        let index = try OmniTodayIndex(catalog: catalog, items: items, workScope: workScope)
        return (index.folders, index)
    }

    @MainActor func verifyOutput(store: PlanStore, page: WorkWeekPage, draft: WorkWeekDraft,
                                 filter: OmniTodayIndex.Filter, current: [Shelf] = []) throws {
        guard version == page.version, zone == TimeZone.current, page.week.opened == opened
        else { throw PlanReport.Format.stale }
        _ = try page.report(for: draft, filter: filter)
        try store.checkRevision(version)
        if draft.includeLinks {
            try ReportMaterials.verify(page.week.completed, store: store, original: shelves, current: current)
        }
    }
}

/// Aggregate counts once per range, independently of the summary editor.
struct WorkWeekPage: Sendable {
    let week: WorkWeek
    let version: UUID
    let customers: Int
    let projects: Int
    let extras: Int
    let libraries: Set<UUID>
    private let documents: [EntryKey: WorkDayReport.DocumentReference]

    init(input: WorkWeekInput, start: Date, filter: OmniTodayIndex.Filter,
         reportFolders: Set<String>? = nil) throws {
        week = try input.load(start: start, filter: filter, reportFolders: reportFolders)
        version = input.version
        libraries = Set(week.completed.flatMap(\.documentKeys).map(\.library))
        documents = try ReportMaterials.references(week.completed, shelves: input.shelves)
        let report = WorkWeekReport(week: week)
        customers = report.customerCount
        projects = report.projectCount
        extras = report.extraCount
    }

    func matches(start: Date, filter: OmniTodayIndex.Filter, reportFolders: Set<String>? = nil) -> Bool {
        week.start == start && week.filter == filter && week.reportFolders == reportFolders
    }

    func report(for draft: WorkWeekDraft, filter: OmniTodayIndex.Filter) throws -> WorkWeekReport {
        guard matches(start: draft.start, filter: filter, reportFolders: draft.reportFolders),
              draft.highlights?.isSubset(of: week.completedIDs) ?? true else { throw PlanReport.Format.stale }
        return WorkWeekReport(week: week, documents: draft.includeLinks ? documents : [:])
    }
}
