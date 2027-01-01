import AppKit
import SwiftUI
import OSLog
import IsleCore
import IslePlanning

struct WeekReflectionView: View {
    private typealias Copy = WeekReflection.Copy
    private typealias Style = WeekPlanStyle
    private enum UI {
        static let width: CGFloat = 720, height: CGFloat = 558
        static let approve = "已核对混合来源，允许复制本次复盘"
        static let refresh = "刷新", done = "完成", copy = "复制复盘"
        static let unavailable = "暂时无法复盘", errorSymbol = "calendar.badge.exclamationmark"
        static let empty = "暂无记录", emptySymbol = "calendar"
        static let privacy = "本机分析 · 仅复制统计和不含名称的提示"
        static let busy = "暂时无法打开任务，已保留未保存的修改。"
        static let next = "安排到下周", nextIcon = "calendar.badge.plus"
        static let nextHelp = "按当前筛选核对未完成任务，分段任务只补缺少的时长"
        static let copied = "已复制复盘", failed = "复制失败"
    }

    private struct Query: Equatable, Sendable {
        let generation, refresh: UUID
        let filter: PlanFilter
        let omniEnabled: Bool
        let issue: String?
        let zone = TimeZone.current
    }

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let filter: PlanFilter
    let omniEnabled: Bool
    let edit: (PlanItem, PlanFilter) -> Bool
    @Environment(\.dismiss) private var dismiss
    @UIState private var refresh = UUID()
    @UIState private var loaded: Query?
    @UIState private var report: WeekReflection?
    @UIState private var problem: String?
    @UIState private var notice: String?
    @UIState private var archiveSnapshot: WeekBaselineArchive.Snapshot?
    @UIState private var warning: String?
    @UIState private var consent = CustomerReportConsent()
    @UIState private var checkLinks: (@Sendable () throws -> Void)?
    @UIState private var handoff: SmartBatchInput?
    @UIState private var previewID = UUID()

    private var canCopy: Bool {
        loaded == query && report?.analysis.empty == false && consent.allows(filter.customer?.sources, preview: previewID)
    }

    private var query: Query {
        Query(generation: store.generation, refresh: refresh, filter: filter, omniEnabled: omniEnabled, issue: store.issue)
    }

    var body: some View {
        Group {
            if let handoff, let key = loaded, key == query, report != nil {
                SmartBatchPanel(model: model, store: store, input: handoff, validateSource: {
                    guard self.handoff?.id == handoff.id, let snapshot = archiveSnapshot,
                          PlanPolicy.calendar.isDate(handoff.reference, inSameDayAs: .now),
                          model.omniEnabled == key.omniEnabled else { throw WeekContinuation.changed }
                    try check(key, snapshot: snapshot)
                }, inspect: { item in
                    open(item.reviewIdentity)
                }, cancel: { self.handoff = nil }, finish: { _ in dismiss() })
                .id(handoff.id)
            } else {
                review
            }
        }
        .frame(width: UI.width, height: UI.height)
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
        .task(id: query) { await load(query) }
        .task(id: loaded) { await monitorBaseline() }
        .task(id: query) { await monitorLinks(query) }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refresh = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refresh = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in refresh = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            refresh = UUID()
        }
    }

    private var review: some View {
        VStack(spacing: .zero) {
            HStack {
                Text(Copy.title).font(.title2.bold())
                Spacer()
                Button(UI.refresh) { refresh = UUID() }
                Button(UI.done) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(Style.dayTop)
            Divider()
            GoalReflectionLine(model: model, store: store, goalStore: model.goals,
                               start: filter.interval.start, end: filter.interval.end)
            Group {
                if loaded != query {
                    ProgressView().controlSize(.small)
                } else if let report {
                    if report.analysis.empty && report.analysis.progress.isEmpty && report.analysis.weeklyGoals.isEmpty &&
                        !report.analysis.trend.contains(where: { $0.minutes != nil || $0.seconds > .zero }) {
                        BlankState(symbol: UI.emptySymbol, title: UI.empty, detail: warning ?? Copy.noData)
                    } else {
                        WeekVariancePanel(report: report, warning: warning, open: open).id(previewID)
                    }
                } else {
                    BlankState(symbol: UI.errorSymbol, title: UI.unavailable, detail: problem ?? UI.unavailable)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if filter.customer?.sources == .all, loaded == query, report?.analysis.empty == false {
                Toggle(UI.approve, isOn: Binding(
                    get: { canCopy },
                    set: { consent.set($0, for: previewID) }
                )).toggleStyle(.checkbox).padding(.top, Style.dayCountSpacing)
            }
            HStack {
                Text(notice ?? UI.privacy).font(.callout).foregroundStyle(Ink.secondary)
                Spacer()
                if loaded == query, report?.analysis.empty == false, archiveSnapshot != nil,
                   let target = PlanPolicy.calendar.dateInterval(of: .weekOfYear, for: filter.interval.end),
                   target.end > Date.now {
                    Button(UI.next, systemImage: UI.nextIcon, action: prepareNextWeek)
                        .help(UI.nextHelp).buttonStyle(.borderedProminent)
                }
                Button(UI.copy, action: copy)
                    .disabled(!canCopy)
            }
            .padding(Style.dayTop)
        }
    }

    private func prepareNextWeek() {
        guard let key = loaded, key == query, let report, let archiveSnapshot else { return }
        do {
            try check(key, snapshot: archiveSnapshot)
        } catch { expire(); return }
        do {
            handoff = try WeekContinuation.input(analysis: report.analysis, focus: key.filter.focus,
                items: store.items, version: key.generation, omniEnabled: key.omniEnabled, now: .now, catalog: store.catalog)
            notice = nil
            PlanArchivePolicy.log.debug("Weekly continuation preview opened")
        } catch {
            notice = (error as? Problem)?.message ?? UI.unavailable
        }
    }

    private func expire() {
        handoff = nil
        problem = PlanArchivePolicy.stale.message
        notice = nil
        report = nil
        previewID = UUID()
        PlanArchivePolicy.log.warning("Outdated weekly reflection hidden")
    }

    private func monitorLinks(_ key: Query) async {
        guard store.preferences.group == .library else { return }
        do { try await store.taskLinks.monitorRevision() }
        catch { if !Task.isCancelled, key == query { expire() } }
    }

    private func monitorBaseline() async {
        guard let key = loaded, key == query, let archiveSnapshot, report != nil else { return }
        let archive = WeekBaselineArchive(home: store.reportHome)
        do {
            try await LocalArchiveFile<WeekBaselinePolicy>.monitor(home: archive.home, allowMissing: archiveSnapshot.isEmpty) {
                try archive.check(archiveSnapshot)
            }
        } catch { if !Task.isCancelled, key == query { expire() } }
    }

    private func check(_ key: Query, snapshot: WeekBaselineArchive.Snapshot?) throws {
        guard key == query else { throw PlanArchivePolicy.stale }
        try store.checkRevision(key.generation)
        try checkLinks?()
        if let snapshot { try WeekBaselineArchive(home: store.reportHome).check(snapshot) }
    }

    private func load(_ request: Query) async {
        guard request == query else { return }
        handoff = nil
        previewID = UUID()
        notice = nil
        report = nil
        loaded = nil
        warning = nil
        archiveSnapshot = nil
        problem = request.issue
        guard request.issue == nil else { loaded = request; return }
        store.captureWeekIfNeeded()
        checkLinks = store.preferences.group == .library ? store.taskLinks.reviewRevisionCheck() : nil
        let constraints = store.catalog
        let catalog = request.omniEnabled ? constraints : nil
        let archive = WeekBaselineArchive(home: store.reportHome)
        let worker = Task.detached(priority: .userInitiated) {
            [items = store.items, preferences = store.preferences, dependencies = store.dependencies] in
            let snapshot = try? archive.read()
            try Task.checkCancellation()
            let value = try WeekReflection(items: items, preferences: preferences, filter: request.filter,
                                            catalog: catalog, dependencies: dependencies, now: .now,
                                            history: snapshot?.history ?? .init(), constraintCatalog: constraints)
            return (value, snapshot)
        }
        do {
            let (value, snapshot) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                          onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == query else { return }
            try check(request, snapshot: snapshot)
            if snapshot == nil {
                warning = WeekBaselinePolicy.unavailable.message
                PlanArchivePolicy.log.warning("Weekly reflection using current schedule only")
            }
            archiveSnapshot = snapshot
            report = value
            loaded = request
            let analysis = value.analysis
            PlanArchivePolicy.log.debug("Weekly reflection ready, planned=\(analysis.planned), comparable=\(analysis.comparable)")
            try await store.monitorRevision(request.generation)
        } catch {
            guard !Task.isCancelled, request == query else { return }
            problem = error.localizedDescription
            handoff = nil
            report = nil
            loaded = request
            PlanArchivePolicy.log.error("Weekly reflection unavailable")
        }
    }

    private func open(_ id: UUID) {
        guard let key = loaded, key == query,
              let row = report?.analysis.rows.first(where: { $0.id == id && $0.canOpen }) else { return }
        do {
            try check(key, snapshot: archiveSnapshot)
            guard let item = store.items.first(where: row.matches) else { throw PlanArchivePolicy.stale }
            if !edit(item, key.filter) { notice = UI.busy }
        } catch { expire() }
    }

    private func copy() {
        guard canCopy, let key = loaded, let report else { return }
        do { try check(key, snapshot: archiveSnapshot) }
        catch { expire(); return }
        let board = NSPasteboard.general
        let summary = [Copy.title, report.dates, report.scope, warning, report.analysis.summary]
            .compactMap { $0 }.joined(separator: Copy.lineBreak)
        board.clearContents()
        notice = board.setString(summary, forType: .string) ? UI.copied : UI.failed
    }
}

/// The existing reflection is independent of goals. Report goal scores only
/// when the two civil week intervals really align and live access is verifiable.
private struct GoalReflectionLine: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var goalStore: GoalStore
    let start, end: Date

    var body: some View {
        if goalStore.hasPersistedArchive,
           let cycle = goalStore.activeCycle,
           let windows = try? GoalCycleCalendar.windows(for: cycle),
           let window = windows.first(where: { !$0.isReviewWeek && $0.start == start && $0.endExclusive == end }) {
            GoalWeekReader(model: model, store: store, goalStore: goalStore, cycle: cycle, week: window) { readout in
                HStack(spacing: MistLayout.gap) {
                    Label("\(cycle.title) · 第 \(window.index) 周", systemImage: GoalsUI.icon)
                    Spacer()
                    if readout.summary.isSettled {
                        Text("目标周已结算 \(readout.summary.state.fractionText)")
                            .monospacedDigit().foregroundStyle(Ink.completion)
                    } else if !readout.summary.items.isEmpty {
                        Text("目标承诺暂计 \(readout.summary.state.fractionText)")
                            .monospacedDigit().foregroundStyle(PlanCalendarLayout.amber)
                    } else {
                        Text("本周未确认目标承诺")
                    }
                }
                .font(.caption).foregroundStyle(Ink.secondary)
                .padding(.horizontal, WeekPlanStyle.dayTop).padding(.vertical, MistLayout.gap)
                .background(Ink.paper)
            }
            Divider()
        }
    }
}
