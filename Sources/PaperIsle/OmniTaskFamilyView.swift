import SwiftUI
import OSLog

/// Task details show the direct relationships in the saved snapshot, including
/// cancelled and unscheduled tasks, independently of the calendar's filters.
struct OmniTaskFamilyView: View {
    private enum UI {
        static let parent = "上级任务", children = "子任务", unscheduled = "未排期"
        static let saveFirst = "切换任务前，请先保存本机更改。"
        static let unavailable = "任务层级已变化或无法读取，请重新打开任务详情。"
        static let previous = "上一页", next = "下一页", open = "chevron.right"
        static let titleLines = 2, pageSize = 6
        static func count(_ value: Int) -> String { "共 \(value) 项" }
        static func nested(_ value: Int) -> String { "\(value) 个子任务" }
        static func range(_ rows: ArraySlice<PlanItem>) -> String { "\(rows.startIndex + 1)–\(rows.endIndex)" }
    }

    private struct Snapshot: Sendable {
        let tree: OmniTaskTree
        let parent: PlanItem?
        let children: [PlanItem]
    }

    @ObservedObject var store: PlanStore
    let item: PlanItem
    let unsaved: Bool
    let navigate: ((PlanItem) -> Void)?
    @Binding var parentPlan: OmniPlanSchedule?
    @UIState private var snapshot: Snapshot?
    @UIState private var rendered: UUID?
    @UIState private var offset = Int.zero

    var body: some View {
        let version = store.generation
        Group {
            if rendered == version {
                if let snapshot {
                    relatives(snapshot, version: version)
                } else {
                    Text(UI.unavailable).font(.callout).foregroundStyle(Ink.secondary)
                }
            } else {
                ProgressView().controlSize(.mini).task(id: version) { await load(version) }
            }
        }
    }

    private func load(_ version: UUID) async {
        let catalog = store.catalog, items = store.items, current = item
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard items.contains(current) else { throw PlanArchivePolicy.stale }
            let tree = try OmniTaskTree(catalog: catalog, items: items)
            return Snapshot(tree: tree, parent: tree.parent(of: current), children: tree.children(of: current))
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await work.value },
                                                               onCancel: { work.cancel() })
            guard !Task.isCancelled, store.generation == version else { return }
            snapshot = result
            if current.origin == .omniFocus, current.remotePlan == nil, current.status.countsAsWork,
               let parent = result.parent, parent.status.countsAsWork {
                parentPlan = result.tree.schedules[parent]?.following
            } else { parentPlan = nil }
        } catch {
            guard !Task.isCancelled, store.generation == version else { return }
            PlanArchivePolicy.log.error("Task detail hierarchy could not be loaded")
            snapshot = nil
            parentPlan = nil
        }
        offset = .zero
        rendered = version
    }

    @ViewBuilder private func relatives(_ data: Snapshot, version: UUID) -> some View {
        if data.parent != nil || !data.children.isEmpty {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                if item.origin == .omniFocus, let parent = data.parent {
                    HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
                        label(UI.parent)
                        row(parent, tree: data.tree, version: version)
                    }
                }
                if !data.children.isEmpty {
                    let page = data.children.dropFirst(offset).prefix(UI.pageSize)
                    HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            label(UI.children)
                            Text(UI.count(data.children.count)).font(.caption).foregroundStyle(Ink.secondary)
                        }
                        VStack(spacing: MistLayout.interval) {
                            ForEach(page) { child in
                                row(child, tree: data.tree, version: version)
                            }
                            if data.children.count > UI.pageSize {
                                HStack {
                                    Button(UI.previous) { offset = max(.zero, page.startIndex - UI.pageSize) }
                                        .disabled(page.startIndex == .zero)
                                    Text(UI.range(page)).monospacedDigit()
                                    Button(UI.next) {
                                        if page.endIndex < data.children.endIndex { offset = page.endIndex }
                                    }.disabled(page.endIndex == data.children.endIndex)
                                }.controlSize(.small)
                            }
                        }
                    }
                }
                if unsaved, navigate != nil {
                    Text(UI.saveFirst).font(.callout).foregroundStyle(Ink.secondary)
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).frame(width: PlannerLayout.fieldWidth, alignment: .leading).foregroundStyle(Ink.secondary)
    }

    @ViewBuilder private func row(_ relative: PlanItem, tree: OmniTaskTree, version: UUID) -> some View {
        let count = tree.children(of: relative).count
        let title = HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
            Text(verbatim: relative.title)
                .foregroundStyle(navigate == nil || unsaved ? Ink.primary : Ink.accent)
                .lineLimit(UI.titleLines).multilineTextAlignment(.leading)
                .strikethrough(relative.status == .cancelled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if count > .zero { Text(UI.nested(count)).font(.caption).foregroundStyle(Ink.secondary).fixedSize() }
            Text(relative.status.label).font(.callout)
                .foregroundStyle(relative.status == .done ? Ink.completion : Ink.secondary).fixedSize()
            Text(tree.schedules[relative]?.fullLabel ?? relative.planned?.formatted(Desktop.dateFormat) ?? UI.unscheduled)
                .font(.callout).foregroundStyle(Ink.secondary).fixedSize()
            if navigate != nil { Image(systemName: UI.open).font(.caption).foregroundStyle(Ink.secondary) }
        }.contentShape(Rectangle()).help(relative.title)
        if let navigate {
            Button {
                guard !unsaved, store.generation == version, store.issue == nil else { return }
                navigate(relative)
            } label: { title }
            .buttonStyle(.plain).disabled(unsaved || store.issue != nil)
        } else {
            title
        }
    }
}
