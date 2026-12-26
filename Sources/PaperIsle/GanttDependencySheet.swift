import SwiftUI
import IsleCore

/// Manage explicit finish-to-start predecessors for a task with immediate cycle rejection.
struct GanttDependencySheet: View {
    @ObservedObject var store: PlanStore
    let task: PlanItem
    @UIState private var query = ""
    @UIState private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var currentPredecessorIDs: Set<UUID> {
        Set(store.dependencies.compactMap { $0.successorID == task.id ? $0.predecessorID : nil })
    }

    private var candidates: [PlanItem] {
        let term = query.clean
        return store.items.filter { item in
            guard item.id != task.id, !item.missing, item.status.countsAsWork else { return false }
            if term.isEmpty { return true }
            return item.title.localizedCaseInsensitiveContains(term) ||
                (item.project?.fullName.localizedCaseInsensitiveContains(term) ?? false)
        }
        .sorted { a, b in
            let aSel = currentPredecessorIDs.contains(a.id)
            let bSel = currentPredecessorIDs.contains(b.id)
            if aSel != bSel { return aSel }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: .zero) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Label("管理前置依赖", systemImage: "link").font(.title3.weight(.semibold))
                    Spacer()
                    Text("已选 \(currentPredecessorIDs.count) 项").font(.callout).foregroundStyle(Ink.secondary)
                }
                Text(verbatim: "目标任务：\(task.title)").font(.callout).foregroundStyle(Ink.secondary).lineLimit(1)
                PlanChoiceSearch(text: $query, prompt: "搜索同项目或跨项目前置任务")
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                    ForEach(candidates.prefix(200)) { candidate in
                        let linked = currentPredecessorIDs.contains(candidate.id)
                        Toggle(isOn: Binding(
                            get: { linked },
                            set: { enabled in toggle(predecessor: candidate, enabled: enabled) }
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
    }

    private func toggle(predecessor: PlanItem, enabled: Bool) {
        error = nil
        var next = store.dependencies
        if enabled {
            next.append(PlanDependency(predecessorID: predecessor.id, successorID: task.id))
        } else {
            next.removeAll { $0.predecessorID == predecessor.id && $0.successorID == task.id }
        }
        do {
            try store.saveDependencies(next, version: store.generation)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
