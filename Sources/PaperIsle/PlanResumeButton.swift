import SwiftUI
import OSLog
import IsleCore

struct PlanResumeButton: View {
    private enum UI {
        static let title = "继续上次", symbol = "arrow.uturn.forward.circle"
        static let help = "在当前筛选范围内，继续最近记录过实际用时的未完成任务，日期不限。"
        static let ended = "上次结束", recent = "上次投入", total = "累计投入", estimate = "预计"
        static let note = "进度备注", materialIcon = "doc.text"
        static let edit = "任务详情"
        static let width: CGFloat = 316
        static let noteLines = 4, materialLimit = 3
        static func materials(_ count: Int) -> String { "关联资料 \(count) 篇" }
    }

    private struct Query: Equatable, Sendable {
        let generation: UUID
        let filter: PlanFilter
        let omniEnabled: Bool
        let available: Bool
        let day = PlanPolicy.calendar.startOfDay(for: .now)
        let zone = TimeZone.current
    }

    @ObservedObject var store: PlanStore
    let filter: PlanFilter
    let omniEnabled: Bool
    let edit: (PlanItem) -> Void
    var model: Workspace? = nil
    @Environment(\.isEnabled) private var enabled
    @UIState private var loaded: (query: Query, result: PlanResume)?
    @UIState private var presented = false

    private var query: Query {
        Query(generation: store.generation, filter: filter, omniEnabled: omniEnabled, available: store.issue == nil)
    }

    var body: some View {
        let request = query
        ZStack {
            if let loaded, loaded.query == request {
                Button { presented = true } label: { Label(UI.title, systemImage: UI.symbol) }
                    .fixedSize().help(UI.help)
                    .popover(isPresented: $presented) { preview(loaded.result, request: request) }
            }
        }
        .task(id: request) { await load(request) }
    }

    private func preview(_ value: PlanResume, request: Query) -> some View {
        let item = value.item
        let keys = item.documentKeys
        return VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(verbatim: item.title).font(.headline).lineLimit(PlanCalendarLayout.titleLines)
            if let project = item.project {
                Text(verbatim: project.fullName).font(.caption).foregroundStyle(Ink.secondary)
                    .lineLimit(PlanCalendarLayout.projectLines)
            }
            VStack(spacing: MistLayout.gap) {
                LabeledContent(UI.ended, value: value.endedAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent(UI.recent, value: PlanWorkFormat.duration(value.lastSeconds))
                LabeledContent(UI.total, value: PlanWorkFormat.duration(value.totalSeconds))
                if let estimate = item.estimatedMinutes {
                    LabeledContent(UI.estimate, value: PlanTimeModel.formatMinutes(estimate))
                }
            }
            .monospacedDigit()
            if !item.note.clean.isEmpty {
                Divider()
                Text(UI.note).font(.caption).foregroundStyle(Ink.secondary)
                Text(verbatim: item.note.clean).lineLimit(UI.noteLines).textSelection(.enabled)
            }
            if !keys.isEmpty {
                Divider()
                Text(UI.materials(keys.count)).font(.caption).foregroundStyle(Ink.secondary)
                if let model {
                    ForEach(keys.prefix(UI.materialLimit), id: \.self) { key in
                        Label {
                            Text(verbatim: model.materialEntry(key)?.doc.title ?? MaterialPolicy.unavailable)
                                .lineLimit(PlanCalendarLayout.secondaryLines)
                        } icon: { Image(systemName: UI.materialIcon) }
                    }
                }
            }
            Divider()
            Button(UI.edit) { open(value, request: request) }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(width: UI.width, alignment: .leading)
        .padding(MistLayout.toolbarInset)
    }

    private func open(_ value: PlanResume, request: Query) {
        guard presented else { return }
        presented = false
        guard enabled, request == query, loaded?.query == request, store.items.contains(value.item),
              model == nil || model?.omniEnabled == request.omniEnabled else {
            PlanArchivePolicy.log.debug("Ignored stale task resume action")
            return
        }
        edit(value.item)
    }

    private func load(_ request: Query) async {
        guard request == query else { return }
        presented = false
        loaded = nil
        guard request.available else { return }
        let worker = Task.detached(priority: .userInitiated) {
            [items = store.items, preferences = store.preferences, catalog = store.catalog, edges = store.dependencies] in
            try PlanResume.latest(in: items, preferences: preferences, filter: request.filter,
                                  catalog: catalog, dependencies: edges, omniEnabled: request.omniEnabled, now: .now)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == query, let result else { return }
            loaded = (request, result)
        } catch is CancellationError {
        } catch {
            PlanArchivePolicy.log.warning("Task resume unavailable for current scope")
        }
    }
}
