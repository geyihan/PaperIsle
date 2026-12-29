import SwiftUI
import OSLog
import IsleCore

struct PlanResumeButton: View {
    private enum UI {
        static let title = "继续上次", symbol = "arrow.uturn.forward.circle"
        static let help = "在当前范围继续最近记录过进展或实际用时的未完成任务。"
        static let ended = "上次结束", recent = "上次投入", total = "累计投入", estimate = "预计"
        static let note = "进度备注", materialIcon = "doc.text"
        static let edit = "任务详情", recorded = "记录进展于"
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
    var continueTask: ((PlanItem) -> Void)? = nil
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
                LabeledContent(value.lastSeconds == .zero ? UI.recorded : UI.ended,
                               value: value.endedAt.formatted(date: .abbreviated, time: .shortened))
                if value.lastSeconds > .zero {
                    LabeledContent(UI.recent, value: PlanWorkFormat.duration(value.lastSeconds))
                }
                LabeledContent(UI.total, value: PlanWorkFormat.duration(value.totalSeconds))
                if let estimate = item.estimatedMinutes {
                    LabeledContent(UI.estimate, value: PlanTimeModel.formatMinutes(estimate))
                }
            }
            .monospacedDigit()
            if let record = item.latestProgress {
                Divider()
                if !record.summary.isEmpty {
                    Text(ProgressEntryUI.latest).font(.caption).foregroundStyle(Ink.secondary)
                    Text(verbatim: record.summary).lineLimit(UI.noteLines).textSelection(.enabled)
                }
                if !record.next.isEmpty {
                    Text(ProgressEntryUI.next).font(.caption).foregroundStyle(Ink.secondary)
                    Text(verbatim: record.next).lineLimit(UI.noteLines).textSelection(.enabled)
                }
            } else if !item.note.clean.isEmpty {
                Divider()
                Text(UI.note).font(.caption).foregroundStyle(Ink.secondary)
                Text(verbatim: item.note.clean).lineLimit(UI.noteLines).textSelection(.enabled)
            }
            if !keys.isEmpty {
                Divider()
                Text(UI.materials(keys.count)).font(.caption).foregroundStyle(Ink.secondary)
                if let model {
                    ForEach(keys.prefix(UI.materialLimit), id: \.self) { key in
                        let entry = model.materialEntry(key)
                        Button {
                            open(value, request: request) { selected in
                                do {
                                    try store.checkRevision(request.generation)
                                    guard let entry, model.isTaskSourceCurrent(entry),
                                          selected.documentKeys.contains(key) else { throw ExistingTaskLink.staleDocument }
                                    let anchor = selected.materials?.first(where: { $0.key == key })?.anchor
                                    let target = selected.key == key ? selected :
                                        PlanItem(title: entry.doc.title, key: key, anchor: anchor)
                                    try model.revealPlan(target)
                                } catch { model.notify(error.localizedDescription) }
                            }
                        } label: {
                            Label {
                                Text(verbatim: entry?.doc.title ?? MaterialPolicy.unavailable)
                                    .lineLimit(PlanCalendarLayout.secondaryLines)
                            } icon: { Image(systemName: UI.materialIcon) }
                        }
                        .buttonStyle(.link).disabled(entry == nil || model.inProgress)
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Button(UI.edit) { open(value, request: request, action: edit) }
                if let continueTask {
                    Button(ProgressEntryUI.resume) { open(value, request: request, action: continueTask) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(width: UI.width, alignment: .leading)
        .padding(MistLayout.toolbarInset)
    }

    private func open(_ value: PlanResume, request: Query, action: (PlanItem) -> Void) {
        guard presented else { return }
        presented = false
        guard enabled, request == query, loaded?.query == request, store.items.contains(value.item),
              model == nil || model?.omniEnabled == request.omniEnabled else {
            PlanArchivePolicy.log.debug("Ignored stale task resume action")
            return
        }
        action(value.item)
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
