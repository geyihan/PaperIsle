import SwiftUI
import IsleCore

struct ReportBrowser: View {
    @ObservedObject var model: Workspace
    @ObservedObject var sync: OmniRefreshController
    let present: (PlanDialog?) -> Void
    @UIState private var failed = false
    @UIState private var entries = [ReportArchive.Listing]()
    @UIState private var unreadable = 0
    @UIState private var recovery: String?
    @UIState private var candidate: ReportArchive.Listing?
    @UIState private var busy = false
    private enum Copy {
        static let fork = "按当前计划另存新稿"
        static let changes = "按原筛选和模板重新统计，只带入当前稿的手写内容。请重新选择明细并核对工作范围。旧稿保留。"
        static let historyOnly = "当前稿没有手写内容。下方历史文字仅供复制，不会自动带入新稿。"
    }

    var body: some View {
        Group {
            if let recovery {
                VStack(alignment: .leading) {
                    Text(ReportDraftUI.recovery)
                    ScrollView { Text(verbatim: recovery).textSelection(.enabled) }
                    if let candidate {
                        Text(Copy.changes).font(.callout)
                        Button(Copy.fork) { recheck(candidate) }
                    }
                    Button(ReportDraftUI.back) { self.recovery = nil; candidate = nil }.keyboardShortcut(.cancelAction)
                }.padding().frame(width: WorkDayUI.size.width, height: WorkDayUI.size.height)
            } else {
                ReportDraftList(entries: entries, unreadable: unreadable,
                                open: { handle($0, deleting: false) },
                                remove: { handle($0, deleting: true) }, close: { present(nil) })
            }
        }.disabled(busy).overlay { if busy { ProgressView() } }
        .interactiveDismissDisabled(busy)
        .alert(ReportPolicy.unavailable.localizedDescription, isPresented: $failed) {}
        .task { await reload() }
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        let archive = ReportArchive(home: model.plans.reportHome)
        let task = Task.detached { try archive.list() }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                               onCancel: { task.cancel() })
            entries = result.entries
            unreadable = result.unreadable
        } catch { if !Task.isCancelled { failed = true } }
    }

    private func handle(_ item: ReportArchive.Listing, deleting: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            let store = model.plans
            let archive = ReportArchive(home: store.reportHome)
            do {
                if deleting {
                    try await Task.detached { try archive.remove(id: item.id, expected: item.revision) }.value
                    await reload()
                    return
                }
                let book = try await Task.detached { try archive.read(item.id) }.value
                guard book.revision == item.revision else { throw ReportPolicy.stale }
                let entry = book.current
                do {
                    guard entry.context.kind == .retrospective || (model.omniEnabled && !sync.requiresRefresh),
                          entry.context.zone == TimeZone.current.identifier,
                          entry.context.date <= .now else { throw PlanReport.Format.stale }
                    try entry.source.check(store: store, shelves: model.shelves)
                    let scope = entry.context
                    switch entry.content {
                    case .period:
                        if scope.kind == .retrospective {
                            present(.resumeReview(try ReviewInput(model: model, start: scope.date, book: book)))
                            return
                        }
                        guard scope.kind == .month || scope.kind == .quarter else { throw ReportPolicy.stale }
                        let input = try WorkWeekInput(store: store, filter: scope.filter, reportFolders: scope.folders)
                        present(.period(input, scope, book))
                    case .delivery:
                        let input = try DeliveryInput(store: store, shelves: model.shelves, context: scope)
                        present(.delivery(input, book))
                    case .daily:
                        let input = try WorkDayInput(store: store, filter: scope.filter, shelves: model.shelves)
                        present(.resumeDay(input, book))
                    case .weekly:
                        let input = try WorkWeekInput(store: store, filter: scope.filter, shelves: model.shelves,
                                                      reportFolders: scope.folders)
                        present(.resumeWeek(input, book))
                    }
                } catch {
                    // Never fall back to Markdown snapshots or writing-tool output.
                    let previous = book.latestManual
                    recovery = entry.manual.clean.isEmpty && !previous.isEmpty
                        ? Copy.historyOnly + PlanReport.Format.paragraph + previous : previous
                    if entry.context.kind == .retrospective || (model.omniEnabled && !sync.requiresRefresh), store.issue == nil,
                       entry.canRecheck(plan: store.reportDigest) { candidate = item }
                }
            } catch {
                await reload()
                failed = true
            }
        }
    }

    private func recheck(_ item: ReportArchive.Listing) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            let store = model.plans
            let archive = ReportArchive(home: store.reportHome)
            do {
                let book = try await Task.detached { try archive.read(item.id) }.value
                guard book.revision == item.revision else { throw ReportPolicy.stale }
                let next = try book.current.rechecked(plan: store.reportDigest)
                let scope = next.context
                let requiresOmni: Bool
                if scope.kind == .retrospective {
                    let review = try ReviewInput(model: model, start: scope.date)
                    requiresOmni = review.requiresOmni
                    _ = try await Task.detached { try PeriodInput.review(review).load(scope) }.value
                } else {
                    guard model.omniEnabled, !sync.requiresRefresh else { throw ReportPolicy.stale }
                    requiresOmni = true
                    let input = try WorkWeekInput(store: store, filter: scope.filter, reportFolders: scope.folders)
                    try await Task.detached {
                        let (_, index) = try input.choices()
                        _ = try index.visitReportItems(filter: scope.filter, reportFolders: scope.folders) { _ in }
                    }.value
                }
                try next.source.check(store: store, shelves: [])
                guard !requiresOmni || (model.omniEnabled && !sync.requiresRefresh), scope.zone == TimeZone.current.identifier else {
                    throw ReportPolicy.stale
                }
                _ = try await Task.detached {
                    try archive.recheck(id: item.id, expected: item.revision, plan: next.source.plan)
                }.value
                candidate = nil
                recovery = nil
                await reload()
            } catch { failed = true }
        }
    }
}

extension ReportEntry {
    func canRecheck(plan: Data) -> Bool {
        source.plan != plan && source.links == nil && context.kind != .project &&
            context.zone == TimeZone.current.identifier && context.date <= .now
    }

    func rechecked(plan: Data) throws -> ReportEntry {
        try validate()
        guard canRecheck(plan: plan) else { throw ReportPolicy.stale }
        let value: Content
        switch content {
        case .daily(let old):
            var day = WorkDayDraft(date: old.date, summary: old.derivedSummary ? "" : old.summary)
            day.options.upcomingNote = old.options.upcomingNote
            value = .daily(day)
        case .weekly(let old):
            value = .weekly(.init(start: old.start, summary: old.summary, reportFolders: context.folders, highlights: []))
        case .period(let old):
            value = .period(.init(summary: old.summary, highlights: []))
        case .delivery: throw ReportPolicy.stale
        }
        let next = ReportEntry(context: context, source: .init(plan: plan), content: value, layout: layout)
        try next.validate()
        return next
    }
}
