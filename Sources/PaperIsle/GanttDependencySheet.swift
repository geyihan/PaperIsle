import SwiftUI
import IsleCore

struct GanttDependencyChoices: Sendable {
    struct Input: Equatable, Sendable {
        let version: UUID
        let filter: PlanFilter
        let enabled: Bool
        let visibility: String
    }

    static let pageSize = 200
    let input: Input
    let target: PlanItem
    let linked: Set<UUID>
    let edges: [UUID:PlanDependency]
    let rows: [PlanItem]

    static func scopedRows(_ input: Input, items: [PlanItem], catalog: OmniCatalog?,
                           preferences: PlanPreferences) throws -> [PlanItem] {
        let directory = input.enabled ? catalog : nil
        let work = try preferences.workScope.resolve(catalog: directory)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        let visibility = try GanttVisibility.decode(input.visibility)
        let (filtered, _) = try DayRoutineModel.inScopeItems(items, catalog: directory,
            preferences: preferences, filter: input.filter)
        let live = Set(directory?.taskIDs ?? [])
        var result = [PlanItem]()
        for item in filtered where item.status.countsAsWork {
            try Task.checkCancellation()
            guard !visibility.hidden.contains(GanttProjection.projectKey(for: item)) else { continue }
            if item.origin == .omniFocus {
                guard let id = item.remoteID, live.contains(id), !TaskLinkPolicy.isOccurrenceID(id),
                      directory?.completionStates?[id]?.past != true else { continue }
            }
            result.append(item)
        }
        return result
    }

    init(input: Input, target: PlanItem, items: [PlanItem], catalog: OmniCatalog?,
         preferences: PlanPreferences, dependencies: [PlanDependency]) throws {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try PlanDependencyValidator.validate(dependencies, items: items)
        let filtered = try Self.scopedRows(input, items: items, catalog: catalog, preferences: preferences)
        let selected = Set(dependencies.compactMap { $0.successorID == target.id ? $0.predecessorID : nil })
        var ids = Set<UUID>(), candidates = [PlanItem]()
        for item in filtered where item.status.countsAsWork {
            try Task.checkCancellation()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            if item.id == target.id {
                guard item == target else { throw PlanArchivePolicy.stale }
            } else { candidates.append(item) }
        }
        guard ids.contains(target.id) else { throw PlanWorkScope.outside }
        self.target = target
        self.input = input
        let visible = selected.intersection(ids)
        linked = visible
        edges = Dictionary(uniqueKeysWithValues: dependencies.compactMap { edge in
            guard edge.successorID == target.id, visible.contains(edge.predecessorID) else { return nil }
            return (edge.predecessorID, edge)
        })
        // Build the membership index once, not on every sort comparison.
        rows = candidates.sorted { a, b in
            let left = selected.contains(a.id), right = selected.contains(b.id)
            if left != right { return left }
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
        }
    }

    func matching(_ query: String) -> [PlanItem] {
        guard (try? PlanPolicy.checkInput(query, "前置任务搜索", limit: PlanPolicy.maxTitle)) != nil else { return [] }
        let term = query.clean
        return Array(rows.lazy.filter {
            term.isEmpty || $0.title.localizedCaseInsensitiveContains(term) ||
                $0.project?.fullName.localizedCaseInsensitiveContains(term) == true
        }.prefix(Self.pageSize))
    }

    @MainActor func toggle(_ item: PlanItem, enabled: Bool, store: PlanStore, current: Input,
                           lags: GanttLagArchive.Snapshot? = nil) throws {
        guard input == current, rows.contains(item), linked.contains(item.id) != enabled else {
            throw PlanArchivePolicy.stale
        }
        try store.checkRevision(input.version)
        var next = store.dependencies
        if enabled {
            next.append(PlanDependency(predecessorID: item.id, successorID: target.id))
        } else {
            next.removeAll { $0.predecessorID == item.id && $0.successorID == target.id }
        }
        try store.saveDependencies(next, version: input.version, checking: lags)
    }
}

/// Manage explicit finish-to-start predecessors for a task with immediate cycle rejection.
struct GanttDependencySheet: View {
    @ObservedObject var store: PlanStore
    let task: PlanItem
    let filter: PlanFilter
    let omniEnabled: Bool
    let visibility: String
    @UIState private var choices: GanttDependencyChoices?
    @UIState private var lags: GanttLagArchive.Snapshot?
    @UIState private var editing: GanttLagDraft?
    @UIState private var query = ""
    @UIState private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var request: GanttDependencyChoices.Input {
        .init(version: store.generation, filter: filter, enabled: omniEnabled, visibility: visibility)
    }

    var body: some View {
        let input = request
        let current = choices?.input == input ? choices : nil
        VStack(spacing: .zero) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Label("管理前置依赖", systemImage: "link").font(.title3.weight(.semibold))
                    Spacer()
                    Text("已选 \(current?.linked.count ?? .zero) 项").font(.callout).foregroundStyle(Ink.secondary)
                }
                Text(verbatim: current.map { "目标任务：\($0.target.title)" } ?? "正在核对任务范围").font(.callout).foregroundStyle(Ink.secondary).lineLimit(1)
                PlanChoiceSearch(text: $query, prompt: "搜索同项目或跨项目前置任务")
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                    ForEach(current?.matching(query) ?? []) { candidate in
                        let linked = current?.linked.contains(candidate.id) == true
                        HStack(spacing: MistLayout.gap) {
                            Toggle(isOn: Binding(
                                get: { linked },
                                set: { enabled in
                                    guard let current else { return }
                                    do {
                                        guard let lags else { throw GanttLagPolicy.stale }
                                        try GanttLagArchive(home: store.reportHome).check(lags)
                                        try current.toggle(candidate, enabled: enabled, store: store, current: request, lags: lags)
                                        error = nil
                                    } catch { self.error = error.localizedDescription }
                                }
                            )) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: candidate.title).lineLimit(1)
                                        if let path = candidate.project?.fullName {
                                            Text(verbatim: path).font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if let planned = candidate.planned {
                                        Text(planned.formatted(Desktop.dateFormat))
                                            .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            if let edge = current?.edges[candidate.id], let lags {
                                let days = lags.days[edge.id, default: .zero]
                                Button("间隔 \(days) 天") {
                                    editing = GanttLagDraft(input: input, edge: edge, predecessor: candidate,
                                                            snapshot: lags)
                                }
                                .accessibilityLabel("设置\(candidate.title)完成后的间隔，当前 \(days) 天")
                                .fixedSize()
                            }
                        }
                        .padding(.horizontal, MistLayout.gap)
                        .padding(.vertical, 5)
                        .background(linked ? Ink.selected.opacity(0.45) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    }
                }
                .padding(MistLayout.interval)
            }
            .background(Ink.paper)

            Divider()
            HStack {
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text("自动检测并拦截自环与循环依赖。").font(.caption).foregroundStyle(Ink.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: 50)
        }
        .frame(width: 480, height: 460)
        .mistSheet().foregroundStyle(Ink.primary)
        .sheet(item: $editing) { draft in
            if draft.input == request, let current, current.edges[draft.predecessor.id] == draft.edge {
                GanttLagEditor(draft: draft, days: draft.snapshot.days[draft.edge.id, default: .zero]) { days in
                    guard let choices, choices.input == request, request == draft.input,
                          choices.edges[draft.predecessor.id] == draft.edge else { throw GanttLagPolicy.stale }
                    lags = try GanttLagArchive(home: store.reportHome).set(days, edge: draft.edge,
                                                                         replacing: draft.snapshot, store: store)
                    error = nil
                    editing = nil
                }
            } else {
                Button("依赖已变化，关闭间隔设置") { editing = nil }
            }
        }
        .task(id: input) {
            let archive = GanttLagArchive(home: store.reportHome)
            let items = store.items, catalog = omniEnabled ? store.catalog : nil
            let prefs = store.preferences, dependencies = store.dependencies, target = task
            let load = Task.detached(priority: .userInitiated) {
                let choices = try GanttDependencyChoices(input: input, target: target, items: items, catalog: catalog,
                                                          preferences: prefs, dependencies: dependencies)
                let snapshot = try archive.read(version: input.version, items: items, dependencies: dependencies)
                return (choices, snapshot)
            }
            do {
                let next = try await withTaskCancellationHandler(operation: { try await load.value },
                                                                  onCancel: { load.cancel() })
                guard !Task.isCancelled, input == request else { return }
                (choices, lags) = next
                error = nil
            } catch {
                guard !Task.isCancelled, input == request else { return }
                choices = nil
                lags = nil
                self.error = error.localizedDescription
            }
        }
    }
}

private struct GanttLagDraft: Identifiable {
    let input: GanttDependencyChoices.Input
    let edge: PlanDependency
    let predecessor: PlanItem
    let snapshot: GanttLagArchive.Snapshot
    var id: UUID { edge.id }
}

private struct GanttLagEditor: View {
    private enum Layout { static let lines = 3; static let width: CGFloat = 396 }
    let draft: GanttLagDraft
    @UIState var days: Int
    let save: (Int) throws -> Void
    @UIState private var issue: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("设置依赖间隔").font(.title3.bold())
            Text(verbatim: draft.predecessor.title).lineLimit(Layout.lines)
            Stepper("间隔 \(days) 个自然日", value: $days, in: GanttLagPolicy.days)
            Text("间隔为零时，后置任务最早从前置任务结束的次日开始。设置仅用于本机排期建议，不修改任务日期。")
                .foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            if let issue { Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("清零") { days = .zero }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try save(days) } catch { issue = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(PlannerLayout.margin).frame(width: Layout.width)
    }
}
