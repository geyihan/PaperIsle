import AppKit
import SwiftUI
import IsleCore
import OSLog

struct PeriodSheet: View {
    private typealias UI = PeriodUI
    private struct Request: Equatable {
        let scope: ReportContext
        let editor = UUID()
        var draft: PeriodDraft
        var layout: ReportLayout?
        var composition: String?
        var id = UUID()
    }
    private struct Preview {
        let id: UUID
        let report: PlanReport
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    private let input: PeriodInput
    private let onStage: ((WeekScheduleDraft) throws -> Void)?
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    private let stamp: ReportSourceStamp
    private let onNote: (ReportTransfer) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: ReportSession
    @UIState private var request: Request
    @UIState private var page: PeriodPage?
    @UIState private var preview: Preview?
    @UIState private var consent = CustomerReportConsent()
    @UIState private var filtering = false
    @UIState private var showingTrends = false
    @UIState private var invalid = false
    @UIState private var exporting = false
    @UIState private var message: String?
    @UIState private var selecting = false
    @UIState private var writing: ReportWritingRequest?

    init(model: Workspace, input: PeriodInput, scope: ReportContext, book: ReportJournal?,
         onStage: ((WeekScheduleDraft) throws -> Void)? = nil,
         onNote: @escaping (ReportTransfer) -> Void) {
        self.model = model
        self.input = input
        self.onStage = onStage
        self.onNote = onNote
        store = model.plans
        sync = model.omniRefresh
        stamp = ReportSourceStamp(plan: model.plans.reportDigest)
        _session = StateObject(wrappedValue: ReportSession(home: model.plans.reportHome, book: book))
        var value = Request(scope: scope, draft: PeriodDraft())
        if scope.kind == .retrospective { value.draft.highlights = [] }
        if let entry = book?.current, case .period(let saved) = entry.content {
            value.draft = saved
            value.layout = entry.layout
            value.composition = entry.composition
            _invalid = UIState(initialValue: entry.source != stamp || entry.context != scope)
        }
        _request = UIState(initialValue: value)
    }

    private var review: Bool { request.scope.kind == .retrospective }
    private var sources: CustomerSources { review ? .all : request.scope.filter.sources }

    private var valid: Bool {
        !invalid && (!input.requiresOmni || (model.omniEnabled && !sync.requiresRefresh)) && store.issue == nil &&
            input.version == store.generation && request.scope.zone == TimeZone.current.identifier
    }

    private var allowed: Bool {
        valid && preview?.id == request.id && consent.allows(sources, preview: preview?.id)
    }

    var body: some View {
        VStack(spacing: UI.gap) {
            HStack {
                if valid {
                    if review { reviewNavigation } else { navigation }
                }
                Spacer()
                Button(DeliveryUI.close) { if session.flush() { dismiss() } }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if !valid {
                Text(UI.stale)
                ScrollView { Text(verbatim: request.draft.summary).textSelection(.enabled) }
            } else if let page, page.context == request.scope {
                HStack(alignment: .top, spacing: UI.gap) {
                    VStack(alignment: .leading, spacing: UI.gap) {
                        ReportLayoutPicker(home: store.reportHome, audience: .team, layout: binding(\.layout))
                        if !page.trends.isEmpty {
                            HStack {
                                Button(UI.trends) { showingTrends = true }
                                if request.layout?.contains(.trend) != false {
                                    Toggle(UI.includeTrend, isOn: binding(\.draft.includeTrend))
                                }
                            }
                        }
                        PeriodControls(facts: page.facts, draft: binding(\.draft), insights: page.insights,
                                       pickerPaths: page.pickerPaths).id(request.editor)
                    }.frame(width: UI.panel).disabled(request.composition != nil)
                    Divider()
                    VStack(alignment: .leading, spacing: UI.gap) {
                        Text(verbatim: page.scope).lineLimit(2).help(page.scope)
                        if case .work(let work) = input {
                            Text(DeliveryUI.status + PlanReport.Format.date(work.synced, time: true)).font(.caption)
                        }
                        if let preview, preview.id == request.id {
                            ScrollView {
                                Text(verbatim: preview.report.markdown).textSelection(.disabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.accessibilityLabel(UI.body)
                        } else if message == nil { ProgressView() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            } else if message == nil { ProgressView() }
            Spacer(minLength: .zero)
            if let message { Text(message).font(.callout).lineLimit(2).help(message) }
            Divider()
            ReportSaveBar(session: session, pin: pin, close: { dismiss() }, model: model,
                          valid: valid && page != nil, verify: verify, restore: restore)
            if valid {
                HStack {
                    if sources == .all {
                        let token = preview?.id
                        Toggle(review ? ReviewUI.consent : UI.note, isOn: Binding(get: { allowed }, set: { granted in
                            guard token == preview?.id, token == request.id else { return }
                            consent.set(granted, for: token)
                        }))
                            .disabled(preview == nil)
                    }
                    Spacer()
                    Group {
                        Button(DeliveryUI.note, action: transfer)
                        Button(DeliveryUI.export, action: export)
                        Button(DeliveryUI.copy, action: copy).themedPrimary()
                    }.disabled(!allowed)
                }
            }
        }
        .padding(UI.margin).frame(width: UI.size.width, height: UI.size.height)
        .disabled(exporting).interactiveDismissDisabled()
        .onDisappear { session.flush() }
        .sheet(isPresented: $selecting) {
            if valid, let insights = page?.insights, let onStage {
                ReviewSelectionSheet(candidates: insights.candidates, conflicts: insights.conflicts) { ids in
                    guard valid, !ids.isEmpty, ids.isDisjoint(with: insights.conflicts) else { throw ReportPolicy.stale }
                    let draft = WeekScheduleDraft(selected: ids)
                    _ = try insights.board.preview(draft)
                    guard session.flush(pin: true) else { throw ReportPolicy.unavailable }
                    try stamp.check(store: store, shelves: [])
                    try onStage(draft)
                    selecting = false
                }
            }
        }
        .sheet(item: $writing) { value in
            if valid {
                AppleWritingSheet(context: .reportWeek, text: value.text, isCurrent: { current(value) },
                                  verifySource: { try verifyWriting(value) }, apply: { try apply($0, to: value) })
            }
        }
        .onChange(of: appleWritingEnabled) { _, enabled in if !enabled { writing = nil } }
        .sheet(isPresented: $showingTrends) {
            if valid, let page, page.context == request.scope {
                CustomerTrendView(series: page.trends)
            }
        }
        .sheet(isPresented: $filtering) {
            if valid, case .work(let input) = input {
                WorkWeekFilterSheet(input: input, draft: request.scope.filter, reportFolders: request.scope.folders) {
                    change(kind: request.scope.kind, date: request.scope.date, filter: $0, folders: $1)
                }
            }
        }
        .task(id: request.id) { await generate(request) }
        .task {
            do { try await store.monitorRevision(input.version) }
            catch { if !Task.isCancelled { invalid = true } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in invalid = true }
        .onChange(of: valid) { _, active in
            if !active {
                invalid = true
                filtering = false
                selecting = false
                showingTrends = false
                resetOutput()
            }
        }
    }

    @ViewBuilder private var reviewNavigation: some View {
        Text(ReviewUI.title).font(.headline)
        if let insights = page?.insights {
            Button(ReviewUI.stage) { selecting = true }
                .disabled(onStage == nil || insights.candidates.isEmpty || !insights.canSchedule)
        }
        if request.composition != nil {
            Button(ReviewUI.restore) {
                do { try replaceComposition(nil) }
                catch { message = error.localizedDescription }
            }
        } else if appleWritingEnabled, request.layout == nil {
            Button(ReviewUI.writing, action: openWriting).disabled(!allowed)
        }
    }

    private func openWriting() {
        guard review, appleWritingEnabled, request.layout == nil, request.composition == nil,
              let report = checked() else { return }
        do {
            let ticket = try ReportWritingTicket(scope: .week, preview: preview?.id, sources: sources, consent: consent)
            writing = try ReportWritingRequest(ticket: ticket, text: report.body)
        } catch { message = error.localizedDescription }
    }

    private func current(_ value: ReportWritingRequest) -> Bool {
        appleWritingEnabled && writing?.id == value.id && allowed && request.layout == nil &&
            value.ticket.matches(preview: preview?.id, sources: sources, consent: consent)
    }

    private func verifyWriting(_ value: ReportWritingRequest) throws {
        guard current(value) else { throw AppleWritingUI.stale }
        try stamp.check(store: store, shelves: [])
    }

    private func apply(_ text: String, to value: ReportWritingRequest) throws {
        try verifyWriting(value)
        guard let report = preview?.report else { throw AppleWritingUI.stale }
        _ = try value.applying(text, to: report, preview: preview?.id, sources: sources, consent: consent)
        _ = try report.withReviewText(text)
        try replaceComposition(text)
    }

    private func replaceComposition(_ value: String?) throws {
        guard review, valid, request.layout == nil else { throw ReportPolicy.stale }
        if session.book == nil && session.pending == nil { stage() }
        guard session.flush(pin: true) else { throw ReportPolicy.unavailable }
        resetOutput()
        request.composition = value
        request.id = UUID()
        stage()
    }

    @ViewBuilder private var navigation: some View {
        let scope = request.scope
        Picker(UI.kind, selection: Binding(get: { scope.kind }, set: {
            change(kind: $0, date: scope.date, filter: scope.filter, folders: scope.folders)
        })) {
            Text(UI.month).tag(ReportContext.Kind.month)
            Text(UI.quarter).tag(ReportContext.Kind.quarter)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
        Button { shift(-1) } label: { Image(systemName: UI.priorIcon) }.help(UI.previous)
        DatePicker(UI.date, selection: Binding(get: { scope.date }, set: {
            change(kind: scope.kind, date: $0, filter: scope.filter, folders: scope.folders)
        }), in: PlanPolicy.earliest...input.opened, displayedComponents: .date).labelsHidden()
        Button { shift(1) } label: { Image(systemName: UI.nextIcon) }.help(UI.next)
            .disabled((page?.facts.period.end ?? .distantFuture) > input.opened)
        Button(UI.filter) { filtering = true }
    }

    private func shift(_ direction: Int) {
        let scope = request.scope
        guard let unit = scope.kind.periodUnit,
              let date = PlanPolicy.calendar.date(byAdding: unit.component, value: unit.step * direction, to: scope.date)
        else { return }
        change(kind: scope.kind, date: date, filter: scope.filter, folders: scope.folders)
    }

    private func change(kind: ReportContext.Kind, date: Date, filter: OmniTodayIndex.Filter, folders: Set<String>?) {
        do {
            guard valid, let unit = kind.periodUnit else { throw ReportPolicy.stale }
            let period = try ReportPeriod(unit: unit, focus: date, now: input.opened)
            let scope = ReportContext(kind: kind, date: period.start, filter: filter, folders: folders)
            try scope.validate()
            guard scope != request.scope, session.flush() else { return }
            session.reset()
            resetOutput()
            page = nil
            request = Request(scope: scope, draft: PeriodDraft(), layout: request.layout)
        } catch { message = error.localizedDescription }
    }

    private func binding<T: Equatable>(_ path: WritableKeyPath<Request, T>) -> Binding<T> {
        let editor = request.editor
        return Binding(get: { request[keyPath: path] }, set: { value in
            guard editor == request.editor, valid, !exporting, request.composition == nil,
                  request[keyPath: path] != value else { return }
            resetOutput()
            request[keyPath: path] = value
            request.id = UUID()
            stage()
        })
    }

    private func resetOutput() {
        preview = nil
        writing = nil
        message = nil
        consent.set(false, for: nil)
    }

    private func generate(_ value: Request) async {
        guard valid else { return }
        do {
            let current: PeriodPage
            if let page, page.context == value.scope { current = page }
            else {
                let job = Task.detached(priority: .userInitiated) { [input] in
                    try input.load(value.scope)
                }
                current = try await withTaskCancellationHandler(operation: { try await job.value },
                                                               onCancel: { job.cancel() })
                guard valid, !Task.isCancelled, value.id == request.id else { return }
                page = current
                ReportPolicy.log.debug("Period aggregation complete")
            }
            let work = Task.detached {
                let report = try current.report(draft: value.draft, layout: value.layout)
                guard let text = value.composition else { return report }
                guard value.scope.kind == .retrospective, value.layout == nil else { throw ReportPolicy.invalid }
                return try report.withReviewText(text)
            }
            let report = try await withTaskCancellationHandler(operation: { try await work.value },
                                                               onCancel: { work.cancel() })
            guard valid, !Task.isCancelled, value.id == request.id else { return }
            preview = Preview(id: value.id, report: report)
            if session.pending != nil { stage() }
            else { session.completeSnapshot(report.markdown) }
        } catch {
            if !Task.isCancelled, value.id == request.id { message = error.localizedDescription }
        }
    }

    private func stage() {
        session.stage(.init(context: request.scope, source: stamp, content: .period(request.draft),
                            composition: request.composition, snapshot: preview?.report.markdown, layout: request.layout))
    }
    private func pin() {
        if session.pending == nil && session.book == nil { stage() }
        session.flush(pin: true)
    }
    private func verify(_ entry: ReportEntry) throws {
        guard valid, entry.context == request.scope, entry.source == stamp else { throw ReportPolicy.stale }
        try stamp.check(store: store, shelves: [])
    }
    private func restore(_ entry: ReportEntry) throws {
        try verify(entry)
        guard case .period(let saved) = entry.content else { throw ReportPolicy.invalid }
        _ = try session.restore(entry.id)
        resetOutput()
        request = Request(scope: entry.context, draft: saved, layout: entry.layout, composition: entry.composition)
    }
    private func checked() -> PlanReport? {
        guard allowed, !exporting else { return nil }
        do { try stamp.check(store: store, shelves: []); return preview?.report }
        catch { invalid = true; return nil }
    }
    private func copy() {
        guard let report = checked() else { return }
        let board = NSPasteboard.general
        board.clearContents()
        message = board.setString(report.markdown, forType: .string) ? DeliveryUI.copied : DeliveryUI.failure
    }
    private func transfer() {
        guard model.canSwitchEditor, model.writable.contains(where: { $0.mode == .local }) else {
            message = PlannerLayout.noteUnavailable
            return
        }
        pin()
        guard session.pending == nil, let report = checked() else { return }
        do { onNote(ReportTransfer(document: try report.draft(), source: stamp, requiresOmni: input.requiresOmni)) }
        catch { message = error.localizedDescription }
    }
    private func export() {
        let token = request.id
        guard let before = checked(), let file = MarkdownExport.destination(named: MarkdownExport.filename(before.filename))
        else { return }
        pin()
        guard session.canExportText, let report = checked(), report.markdown == before.markdown else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                guard allowed, request.id == token else { throw ReportPolicy.stale }
                try stamp.check(store: store, shelves: [])
                let excluded = model.shelves.map(\.library.root) + [Desktop.home]
                try await Task.detached(priority: .userInitiated) {
                    try MarkdownExport.report.write(report.markdown, to: file, excluding: excluded)
                }.value
                message = DeliveryUI.saved
            } catch { message = DeliveryUI.failure }
        }
    }
}
