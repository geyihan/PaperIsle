import Foundation
import IsleCore

/// A report uses a single plan revision and the filters that were active at
/// entry. The pending/completed tab only controls the list, never the report.
struct WorkDayInput: Sendable {
    static let unavailable = Problem("请先在计划中心完整读取 OmniFocus，再生成工作日报。")
    private let items: [PlanItem]
    private let catalog: OmniCatalog
    private let workScope: PlanWorkScope
    private let shelves: [Shelf]
    let filter: OmniTodayIndex.Filter
    let version: UUID
    let synced: Date
    let opened: Date
    private let zone = TimeZone.current

    @MainActor init(store: PlanStore, filter: OmniTodayIndex.Filter, shelves: [Shelf], now: Date = .now) throws {
        guard let catalog = store.catalog, let synced = store.lastSync else { throw Self.unavailable }
        try filter.validateSources()
        try PlanPolicy.validateDate(now)
        try PlanPolicy.validateDate(synced)
        try store.checkRevision(store.generation)
        self.items = store.items
        self.catalog = catalog
        self.workScope = store.preferences.workScope
        self.shelves = shelves
        self.filter = filter
        self.version = store.generation
        self.synced = synced
        self.opened = now
    }

    func load(date: Date) throws -> WorkDayPage {
        guard zone == TimeZone.current else { throw PlanReport.Format.stale }
        let day = try WorkDay.make(items: items, catalog: catalog, filter: filter, date: date, now: opened,
                                   workScope: workScope)
        return try WorkDayPage(day: day, shelves: shelves, version: version)
    }

    @MainActor func verifyOutput(store: PlanStore, page: WorkDayPage, draft: WorkDayDraft, current: [Shelf]) throws {
        guard page.version == version, page.day.date == draft.date, page.day.filter == filter,
              page.day.opened == opened, zone == TimeZone.current
        else { throw PlanReport.Format.stale }
        try store.checkRevision(version)
        if draft.options.includeLinks {
            try verifyLinks(store: store, day: page.day, current: current)
        }
    }

    func verifyMounts(day: WorkDay, current: [Shelf]) throws {
        try ReportMaterials.verifyMounts(day.completed, original: shelves, current: current)
    }

    /// A rename, unmount or new mount cannot silently substitute titles when
    /// the user is about to copy the preview. Unrelated libraries are ignored.
    @MainActor func verifyLinks(store: PlanStore, day: WorkDay, current: [Shelf]) throws {
        try ReportMaterials.verify(day.completed, store: store, original: shelves, current: current)
    }
}

enum ReportMaterials {
    @MainActor static func verify(_ tasks: [PlanItem], store: PlanStore, original shelves: [Shelf], current: [Shelf]) throws {
        try store.taskLinks.checkRevision()
        try verifyMounts(tasks, original: shelves, current: current)
    }

    static func verifyMounts(_ tasks: [PlanItem], original shelves: [Shelf], current: [Shelf]) throws {
        let ids = Set(tasks.flatMap(\.documentKeys).map(\.library))
        for id in ids {
            let before = shelves.first { $0.id == id }
            let after = current.first { $0.id == id }
            guard current.filter({ $0.id == id }).count <= 1, shelves.filter({ $0.id == id }).count <= 1,
                  before?.mount == after?.mount, before?.library.revision == after?.library.revision
            else { throw ExistingTaskLink.staleDocument }
        }
    }

    static func references(_ tasks: [PlanItem], shelves: [Shelf]) throws -> [EntryKey: WorkDayReport.DocumentReference] {
        try references(keys: Set(tasks.flatMap(\.documentKeys)), shelves: shelves)
    }

    static func references(keys: Set<EntryKey>, shelves: [Shelf]) throws -> [EntryKey: WorkDayReport.DocumentReference] {
        let ids = Set(keys.map(\.library))
        var references = [EntryKey: WorkDayReport.DocumentReference]()
        for shelf in shelves where ids.contains(shelf.id) {
            for document in shelf.library.documents {
                try Task.checkCancellation()
                let key = EntryKey(library: shelf.id, document: document.id)
                guard keys.contains(key) else { continue }
                guard references[key] == nil, let url = URL(string: key.link) else { throw PlanPolicy.invalid }
                references[key] = .init(title: document.title, url: url)
            }
        }
        return references
    }
}

/// Keep the expensive index independent of the text being edited. Only
/// resolve completed items by the exact library/document ID pair.
struct WorkDayPage: Sendable {
    let id = UUID()
    let day: WorkDay
    let version: UUID
    let libraries: Set<UUID>
    let documents: [EntryKey: WorkDayReport.DocumentReference]

    init(day: WorkDay, shelves: [Shelf], version: UUID) throws {
        self.day = day
        self.version = version
        libraries = Set(day.completed.flatMap(\.documentKeys).map(\.library))
        documents = try ReportMaterials.references(day.completed, shelves: shelves)
    }

    func report(for draft: WorkDayDraft, layout: ReportLayout? = nil) throws -> PlanReport {
        guard day.date == draft.date else { throw PlanReport.Format.stale }
        let input = WorkDayReport(day: day, documents: draft.options.includeLinks ? documents : [:],
                                  summary: draft.summary)
        return try input.make(options: draft.options, layout: layout)
    }

    func writingMaterial(for draft: WorkDayDraft) throws -> String {
        guard day.date == draft.date else { throw PlanReport.Format.stale }
        let input = WorkDayReport(day: day, documents: [:], summary: draft.summary)
        return try input.writingMaterial(options: draft.options)
    }
}

struct WorkDayDraft: Codable, Equatable, Sendable {
    var date: Date
    var options = WorkDayOptions()
    var summary = ""
    var derivedSummary = false

    struct Edits: Equatable {
        let summary: String
        let upcomingNote: String
        let excluded: Set<UUID>
    }

    var edits: Edits {
        Edits(summary: summary, upcomingNote: options.upcomingNote, excluded: options.excludedUpcoming)
    }

    func needsConfirmation(saved: Edits?) -> Bool {
        let current = edits
        guard !current.summary.isEmpty || !current.upcomingNote.isEmpty || !current.excluded.isEmpty
        else { return false }
        return current != saved
    }

    // A file saved without the optional plan did not preserve any changes
    // to that plan. Keep warning before discarding these edits.
    var exportedEdits: Edits {
        options.includeUpcoming ? edits : Edits(summary: summary, upcomingNote: "", excluded: [])
    }

    func moving(to date: Date) -> WorkDayDraft {
        var next = WorkDayDraft(date: PlanPolicy.calendar.startOfDay(for: date))
        next.options.groupByProject = options.groupByProject
        next.options.showTime = options.showTime
        next.options.showExtra = options.showExtra
        return next
    }
}

/// One writing session is tied to the exact report the user reviewed.
/// Only text is handed to the system writing tools.
struct WorkDayWriting: Identifiable {
    enum Mode { case summary, details }
    let id = UUID()
    let mode: Mode
    let text: String
    private let original: WorkDayDraft
    private let preview: UUID
    private let pageID: UUID
    private let sources: CustomerSources

    init(mode: Mode, draft: WorkDayDraft, page: WorkDayPage, preview: UUID?,
         consent: CustomerReportConsent) throws {
        let sources = page.day.filter.sources
        guard let preview, consent.allows(sources, preview: preview), page.day.date == draft.date
        else { throw AppleWritingUI.stale }
        self.mode = mode
        self.original = draft
        self.preview = preview
        pageID = page.id
        self.sources = sources
        switch mode {
        case .summary:
            try PlanPolicy.check(draft.summary, WorkDayUI.summary, limit: WorkDayReport.summaryLimit, lines: true)
            text = draft.summary
        case .details:
            text = try WorkDayReport.writingDetails(day: page.day, options: draft.options)
        }
    }

    func matches(draft: WorkDayDraft, preview: UUID?, consent: CustomerReportConsent) -> Bool {
        self.preview == preview && consent.allows(sources, preview: preview) && original == draft
    }

    func applying(_ result: String, draft: WorkDayDraft, page: WorkDayPage, preview: UUID?,
                  consent: CustomerReportConsent) throws -> WorkDayDraft {
        guard matches(draft: draft, preview: preview, consent: consent),
              pageID == page.id else { throw AppleWritingUI.stale }
        try PlanPolicy.check(result, WorkDayUI.summary, limit: WorkDayReport.summaryLimit, lines: true)
        guard result != original.summary, result != text else { throw AppleWritingUI.unchanged }
        var next = draft
        next.summary = result
        next.derivedSummary = true
        // Markdown escaping and optional sections share the report's size limit.
        _ = try page.report(for: next)
        return next
    }
}
