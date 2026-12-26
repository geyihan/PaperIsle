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
    @UIState private var busy = false

    var body: some View {
        Group {
            if let recovery {
                VStack(alignment: .leading) {
                    Text(ReportDraftUI.recovery)
                    ScrollView { Text(verbatim: recovery).textSelection(.enabled) }
                    Button(ReportDraftUI.back) { self.recovery = nil }.keyboardShortcut(.cancelAction)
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
                    guard model.omniEnabled, !sync.requiresRefresh, entry.context.zone == TimeZone.current.identifier,
                          entry.context.date <= .now else { throw PlanReport.Format.stale }
                    try entry.source.check(store: store, shelves: model.shelves)
                    let scope = entry.context
                    switch entry.content {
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
                    recovery = ([entry] + book.history.reversed()).first { !$0.manual.clean.isEmpty }?.manual ?? ""
                }
            } catch {
                await reload()
                failed = true
            }
        }
    }
}
