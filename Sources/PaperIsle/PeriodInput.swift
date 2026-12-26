import Foundation
import IsleCore

/// Period reports and week reviews share a journal and the same output gates.
/// A review never substitutes the live dashboard for a missing saved snapshot.
enum PeriodInput: Sendable {
    case work(WorkWeekInput)
    case review(ReviewInput)

    var opened: Date {
        switch self {
        case .work(let value): value.opened
        case .review(let value): value.opened
        }
    }
    var version: UUID {
        switch self {
        case .work(let value): value.version
        case .review(let value): value.version
        }
    }
    var requiresOmni: Bool {
        switch self {
        case .work: true
        case .review(let value): value.requiresOmni
        }
    }
    func load(_ scope: ReportContext) throws -> PeriodPage {
        switch self {
        case .work(let value):
            return try PeriodPage(index: value.choices().1, context: scope, now: opened)
        case .review(let value):
            guard value.context == scope else { throw ReportPolicy.invalid }
            let insights = try WeekInsights(start: scope.date, now: opened, items: value.items,
                                            saved: value.saved, workScope: value.work, catalog: value.catalog)
            return try PeriodPage(review: insights, context: scope)
        }
    }
}

struct ReviewInput: Identifiable, Sendable {
    let id = UUID()
    let version: UUID
    let context: ReportContext
    let opened: Date
    let book: ReportJournal?
    let requiresOmni: Bool
    fileprivate let items: [PlanItem]
    fileprivate let catalog: OmniCatalog?
    fileprivate let saved: WeekSnapshot?
    fileprivate let work: PlanWorkScope

    @MainActor init(model: Workspace, start: Date, book: ReportJournal? = nil, now: Date = .now) throws {
        let store = model.plans
        try store.checkRevision(store.generation)
        try PlanPolicy.validateDate(now)
        let context = ReportContext(kind: .retrospective, date: start, filter: .init())
        try context.validate()
        guard start <= now else { throw WeekPolicy.invalidStart }
        if let book {
            try book.validate()
            guard book.current.context == context else { throw ReportPolicy.stale }
            try book.current.source.check(store: store, shelves: [])
        }
        let saved = store.weeks.first { $0.start == start }
        let work = store.preferences.workScope
        let remote = work.requiresCatalog || store.items.contains { $0.origin == .omniFocus }
            || saved?.entries.contains { $0.origin == .omniFocus } == true
        guard !remote || (model.omniEnabled && !model.omniRefresh.requiresRefresh) else {
            throw WorkWeekInput.unavailable
        }
        self.version = store.generation
        self.context = context
        self.opened = now
        self.book = book
        self.requiresOmni = remote
        self.items = store.items
        self.catalog = remote ? store.catalog : nil
        self.saved = saved
        self.work = work
    }
}
