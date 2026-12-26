import SwiftUI
import IsleCore

struct DailyFocusPanel: View {
    enum Scope: Equatable, Sendable { case morning(PlanFilter), today(OmniTodayIndex.Filter) }
    private struct Input: Equatable, Sendable {
        let version: UUID
        let values: ActionPreferences.Values
        let scope: Scope
        let libraries: [CustomerWorkbenchDocuments.Revision]
        let enabled: Bool
        let date: Date
        let zone: TimeZone
    }
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let scope: Scope
    var edit: ((PlanItem) -> Void)?
    @UIState private var now = Date()
    @UIState private var loaded: Input?
    @UIState private var picks = [DailyRecommendations.Pick]()
    @UIState private var expanded = false
    @UIState private var problem: String?
    private var input: Input {
        .init(version: store.generation, values: model.planner.actions.values, scope: scope,
              libraries: model.shelves.map(CustomerWorkbenchDocuments.Revision.init),
              enabled: model.omniEnabled, date: now, zone: .current)
    }

    var body: some View {
        let request = input
        if request.values.rules.recommend {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                if loaded == request && !picks.isEmpty {
                    HStack {
                        Label("今日聚焦", systemImage: "scope").font(.headline)
                        Spacer()
                        if picks.count > request.values.rules.count {
                            Button(expanded ? "收起" : "显示全部") { expanded.toggle() }
                        }
                    }
                    ForEach(picks.prefix(expanded ? picks.count : request.values.rules.count)) { pick in
                        HStack {
                            VStack(alignment: .leading) {
                                if let edit {
                                    Button(pick.item.title) { edit(pick.item) }.buttonStyle(.link).lineLimit(1)
                                } else { Text(verbatim: pick.item.title).lineLimit(1) }
                                Text(pick.reasons.joined(separator: PlanPolicy.separator))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button(pick.focused ? "移出焦点" : "加入焦点") {
                                choose(pick.focused ? .remove : .focus, pick.item, request)
                            }
                            Button("今日忽略") { choose(.ignore, pick.item, request) }
                        }.controlSize(.small)
                    }
                }
                if let error = problem ?? model.planner.actions.problem { Text(error).foregroundStyle(.red) }
            }
            .padding(.horizontal, MistLayout.interval)
            .padding(.vertical, picks.isEmpty ? .zero : MistLayout.gap)
            .task(id: request) { await load(request) }
            .task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(ActionRules.Limits.tick)) } catch { return }
                    now = Date()
                }
            }
        }
    }

    private func choose(_ choice: ActionPreferences.Values.Selection, _ item: PlanItem, _ request: Input) {
        do {
            guard request == input, PlanPolicy.calendar.isDateInToday(request.date),
                  store.items.contains(item), !model.inProgress else { throw OmniSafety.stale }
            try store.checkRevision(request.version)
            var next = request.values
            let active = Set(store.items.lazy.filter {
                !$0.missing && ($0.status == .todo || $0.status == .doing)
            }.map(\.reviewIdentity))
            next.focus.formIntersection(active)
            next.ignored.formIntersection(active)
            try next.choose(choice, item: item, now: Date())
            try model.planner.actions.save(next)
        } catch { problem = error.localizedDescription }
    }

    private func load(_ request: Input) async {
        let items = store.items, catalog = request.enabled ? store.catalog : nil
        let prefs = store.preferences, dependencies = store.dependencies, shelves = model.shelves
        let indexes = model.indexes
        let docs = request.enabled ? store.projectDocuments : [:]
        let job = Task.detached(priority: .userInitiated) {
            let snapshot = try ActionSnapshot(items: items, catalog: catalog, preferences: prefs,
                dependencies: dependencies, rules: request.values.rules, now: request.date)
            var selected = Set<UUID>()
            switch request.scope {
            case .morning(let filter):
                let (rows, _) = try DayRoutineModel.inScopeItems(items, catalog: catalog, preferences: prefs, filter: filter)
                selected = Set(rows.map(\.id))
            case .today(let filter):
                guard let catalog else { throw OmniWritePolicy.refresh }
                let index = try OmniTodayIndex(catalog: catalog, items: items, workScope: prefs.workScope)
                _ = try index.visitReportItems(filter: filter) { selected.insert($0.id) }
            }
            let updates = try DailyRecommendations.Updates(snapshot: snapshot, selected: selected, documents: docs,
                                                           shelves: shelves, indexes: indexes)
            return try DailyRecommendations(snapshot: snapshot, selected: selected, values: request.values,
                                            recent: updates.recent, known: updates.known, documents: docs,
                                            dependencies: dependencies, items: items)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, input == request else { return }
            picks = result.picks
            loaded = request
            problem = nil
        } catch {
            if !Task.isCancelled && input == request { loaded = nil; problem = error.localizedDescription }
        }
    }
}
