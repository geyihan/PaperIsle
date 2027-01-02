import IsleCore
import OSLog
import SwiftUI

struct PlanProjectProgressView: View {
    private typealias Style = WeekPlanStyle
    private typealias Row = PlanProjectProgress.Row
    private enum UI {
        static let width: CGFloat = 820, height: CGFloat = 536, shareWidth: CGFloat = 180
        static let single = 1, titleLines = 2
        static let title = "项目进度", done = "完成", back = "全部项目"
        static let warning = "exclamationmark.triangle", unavailable = "暂时无法查看项目进度"
        static let empty = "当前范围没有任务", emptySymbol = "folder", chevron = "chevron.right"
        static let rule = "进度统计全部日期，含未排期和临时任务，排除已取消和失联任务。"
        static let weekRule = "所选周按实际投入分配，跨周记录按时间拆分。"
        static func remaining(_ count: Int) -> String { "未完成 \(count)" }
        static func invested(_ seconds: Int) -> String { "所选周投入 " + PlanWorkFormat.duration(seconds) }
        static func legacy(_ seconds: Int) -> String { "未归日的 \(PlanWorkFormat.duration(seconds)) 仅计入累计。" }
        static func progress(_ row: Row) -> String {
            "已完成 \(row.finished)/\(row.count) · \(row.rate)   累计 \(PlanWorkFormat.duration(row.totalSeconds))"
        }
    }

    private struct Query: Equatable, Sendable {
        let version: UUID
        let filter: PlanFilter
        let omniEnabled: Bool
        let watchesLinks: Bool
        let zone = TimeZone.current
    }

    private struct Refresh: Equatable {
        let query: Query
        let clock: Date
        var boundary: Date?
    }

    @ObservedObject var store: PlanStore
    let filter: PlanFilter
    let omniEnabled: Bool
    let edit: (PlanItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var loaded: Query?
    @UIState private var report: PlanProjectProgress?
    @UIState private var problem: String?
    @UIState private var project: String?
    @UIState private var clock = Date()

    private var query: Query {
        Query(version: store.generation, filter: filter, omniEnabled: omniEnabled,
              watchesLinks: store.preferences.group == .library && !filter.selected.isEmpty)
    }

    private func allowsHistory(for key: Query) -> Bool {
        !key.filter.hideUnavailable
            && key.filter.source == nil
            && key.filter.customer == nil
            && key.filter.selected.isEmpty
            && !store.preferences.workScope.active
            && store.issue == nil
            && problem == nil
            && loaded == key
    }

    var body: some View {
        let key = query
        let allowHistory = allowsHistory(for: key)
        let activeRow = loaded == key ? project.flatMap { id in report?.rows.first(where: { $0.id == id }) } : nil
        VStack(spacing: .zero) {
            HStack {
                Text(UI.title).font(.title2.bold())
                Spacer()
                if allowHistory, report != nil, activeRow == nil {
                    ProjectPeriodHistoryButton(home: store.reportHome, projectID: nil, items: [], onSelect: nil)
                }
                Button(UI.done) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(Style.dayTop)
            Divider()
            Group {
                if let issue = store.issue ?? problem {
                    BlankState(symbol: UI.warning, title: UI.unavailable, detail: issue)
                } else if let report, loaded == key {
                    if let row = activeRow {
                        tasks(row, hierarchy: report.hierarchy, key: key)
                    } else if report.rows.isEmpty {
                        BlankState(symbol: UI.emptySymbol, title: UI.empty, detail: report.scope)
                    } else {
                        projects(report, key: key, allowHistory: allowHistory)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: UI.width, height: UI.height)
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
        .monospacedDigit()
        .task(id: Refresh(query: key, clock: clock)) { await load(key) }
        .task(id: Refresh(query: key, clock: clock, boundary: report?.nextExecutionChange)) {
            guard loaded == key, let change = report?.nextExecutionChange, change > clock else { return }
            let delay = change.timeIntervalSinceNow
            guard delay.isFinite else { return }
            if delay > .zero {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
            }
            if !Task.isCancelled, query == key { clock = .now }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clock = .now }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            clock = .now
        }
        .task(id: key) {
            guard key.watchesLinks else { return }
            do { try await store.taskLinks.monitorRevision() }
            catch { if !Task.isCancelled, query == key { expire() } }
        }
    }

    private func projects(_ value: PlanProjectProgress, key: Query, allowHistory: Bool) -> some View {
        VStack(alignment: .leading, spacing: .zero) {
            VStack(alignment: .leading, spacing: Style.gap) {
                HStack {
                    Text(value.dates)
                    Spacer()
                    Text(UI.invested(value.weekSeconds)).foregroundStyle(Style.running)
                }
                .font(.title3.weight(.semibold))
                Text(value.scope).font(.callout).foregroundStyle(Ink.secondary)
            }
            .padding(Style.dayTop)
            Divider()
            ScrollView {
                LazyVStack(spacing: .zero) {
                    ForEach(value.rows) { row in
                        HStack(spacing: Style.dayInset) {
                            VStack(alignment: .leading, spacing: Style.gap) {
                                Text(row.path).font(.headline).lineLimit(UI.single).truncationMode(.middle).help(row.path)
                                Text(UI.progress(row)).font(.callout).foregroundStyle(Ink.secondary)
                            }
                            Spacer(minLength: .zero)
                            VStack(alignment: .leading, spacing: Style.gap) {
                                HStack {
                                    Text(PlanWorkFormat.duration(row.weekSeconds))
                                    Spacer()
                                    Text(PlanStats.rate(finished: row.weekSeconds, total: value.weekSeconds))
                                        .foregroundStyle(Ink.secondary)
                                }
                                WeekPlanTrack(fraction: value.weekSeconds > .zero
                                    ? Double(row.weekSeconds) / Double(value.weekSeconds) : .zero,
                                    background: Style.selected, tint: Style.running)
                            }
                            .frame(width: UI.shareWidth)
                            if row.id != PlanProjection.unassigned {
                                ProjectPeriodButton(store: store, projectID: row.id, title: row.path,
                                                    items: row.tasks, version: key.version,
                                                    allowHistory: allowHistory)
                                    .fixedSize()
                            }
                            Button(UI.remaining(row.remaining.count)) { project = row.id }
                                .disabled(row.remaining.isEmpty)
                                .fixedSize()
                        }
                        .padding(Style.dayTop)
                        Divider()
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: Style.gap) {
                Text(UI.rule)
                Text(UI.weekRule + (value.undatedSeconds > .zero ? UI.legacy(value.undatedSeconds) : ""))
            }
            .font(.callout).foregroundStyle(Ink.secondary)
            .padding(Style.dayTop)
        }
    }

    private func tasks(_ row: Row, hierarchy: PlannerListHierarchy, key: Query) -> some View {
        VStack(spacing: .zero) {
            HStack {
                Button(UI.back) { project = nil }
                Text(row.path).font(.headline).lineLimit(UI.single).truncationMode(.middle).help(row.path)
                Spacer()
                Text(UI.remaining(row.remaining.count)).foregroundStyle(Ink.secondary)
            }
            .padding(Style.dayTop)
            Divider()
            ScrollView {
                LazyVStack(spacing: .zero) {
                    if let headings = store.preferences.projectHeadings, !headings.headings(in: row.id).isEmpty {
                        ProjectHeadingRows(row.remaining, project: row.id, headings: headings,
                                           hierarchy: hierarchy, item: \.self) { item in
                            task(item, row: row, key: key)
                        }
                    } else {
                        PlannerTaskRows(row.remaining, hierarchy: hierarchy, item: \.self) { item in
                            task(item, row: row, key: key)
                        }
                    }
                }
            }
        }
    }

    private func task(_ item: PlanItem, row: Row, key: Query) -> some View {
        let status = row.status(for: item)
        return VStack(spacing: .zero) {
            Button { open(item, key: key) } label: {
                HStack(spacing: Style.dayInset) {
                    Text(status.label).foregroundStyle(status == .doing ? Style.running : Ink.secondary)
                    Text(item.title).lineLimit(UI.titleLines).help(item.title)
                    Spacer()
                    Text(item.origin.label).font(.callout).foregroundStyle(Ink.secondary)
                    Image(systemName: UI.chevron).foregroundStyle(Ink.secondary)
                }
                .padding(Style.dayTop)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider()
        }
    }

    private func open(_ item: PlanItem, key: Query) {
        guard key == query, key == loaded, problem == nil, item.isUnfinished else { return }
        do {
            try store.checkRevision(key.version)
            if key.watchesLinks { try store.taskLinks.checkRevision() }
            edit(item)
        } catch { expire() }
    }

    private func expire() {
        problem = PlanArchivePolicy.stale.message
        report = nil
        PlanArchivePolicy.log.warning("Outdated project progress hidden")
    }

    private func load(_ key: Query) async {
        guard key == query, store.issue == nil, problem == nil else { return }
        // The same group IDs can mean different things after changing grouping.
        guard loaded == nil || loaded == key else { expire(); return }
        let catalog = key.omniEnabled ? store.catalog : nil
        let worker = Task.detached(priority: .userInitiated) {
            [items = store.items, preferences = store.preferences, dependencies = store.dependencies] in
            try PlanProjectProgress(items: items, preferences: preferences, filter: key.filter,
                                    catalog: catalog, dependencies: dependencies)
        }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                              onCancel: { worker.cancel() })
            guard !Task.isCancelled, key == query, problem == nil else { return }
            try store.checkRevision(key.version)
            if key.watchesLinks { try store.taskLinks.checkRevision() }
            loaded = key
            report = value
            PlanArchivePolicy.log.debug("Project progress ready, groups=\(value.rows.count)")
            try await store.monitorRevision(key.version)
        } catch {
            guard !Task.isCancelled, key == query else { return }
            problem = error.localizedDescription
            report = nil
            PlanArchivePolicy.log.warning("Could not show project progress")
        }
    }
}
