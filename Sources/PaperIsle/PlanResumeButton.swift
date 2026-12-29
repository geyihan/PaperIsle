import SwiftUI
import OSLog
import IsleCore

struct PlanResumeButton: View {
    private enum UI {
        static let title = "最近推进", symbol = "arrow.uturn.forward.circle"
        static let help = "按项目查看最近记录过进展或实际用时的未完成任务。"
        static let collapse = "只看最近一项", collapsedIcon = "chevron.down", expandedIcon = "chevron.up"
        static let arrange = SmartBatchInput.Source.nextSession.rawValue
        static let focus = "打开专注栏，不自动开始计时。"
        static let local = "保留当前筛选，在进展页继续。"
        static func showAll(_ count: Int) -> String { "展开全部 \(count) 组" }
        static let ended = "上次结束", recent = "上次投入", total = "累计投入", estimate = "预计"
        static let note = "进度备注", materialIcon = "doc.text"
        static let edit = "任务详情", recorded = "记录进展于"
        static let width: CGFloat = 398, height: CGFloat = 420
        static let noteLines = 3
        static func materials(_ count: Int) -> String { "关联资料 \(count) 篇" }
    }

    private struct Query: Equatable, Sendable {
        let generation: UUID
        let filter: PlanFilter
        let omniEnabled: Bool
        let available: Bool
        let pending: Bool
        let today: OmniTodayIndex.Filter?
        let day = PlanPolicy.calendar.startOfDay(for: .now)
        let zone = TimeZone.current
    }

    @ObservedObject var store: PlanStore
    let filter: PlanFilter
    let omniEnabled: Bool
    let edit: (PlanItem) -> Void
    var model: Workspace? = nil
    var continueTask: ((PlanItem) -> Void)? = nil
    var record: ((PlanItem) -> Void)? = nil
    var arrange: ((PlanItem) -> Void)? = nil
    var pending = false
    var today: OmniTodayIndex.Filter? = nil
    @Environment(\.isEnabled) private var enabled
    @UIState private var loaded: (query: Query, result: [PlanResume])?
    @UIState private var presented = false
    @UIState private var expanded = false

    private var query: Query {
        Query(generation: store.generation, filter: filter, omniEnabled: omniEnabled, available: store.issue == nil,
              pending: pending, today: today)
    }

    var body: some View {
        let request = query
        ZStack {
            if let loaded, loaded.query == request {
                Button { expanded = false; presented = true } label: { Label(UI.title, systemImage: UI.symbol) }
                    .fixedSize().help(UI.help)
                    .accessibilityLabel(UI.title)
                    .popover(isPresented: $presented) { projects(loaded.result, request: request) }
            }
        }
        .task(id: request) { await load(request) }
    }

    private func projects(_ rows: [PlanResume], request: Query) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.title).font(.headline)
                Spacer()
                if rows.count > PlanProgressPolicy.single {
                    Button { expanded.toggle() } label: {
                        Label(expanded ? UI.collapse : UI.showAll(rows.count),
                              systemImage: expanded ? UI.expandedIcon : UI.collapsedIcon)
                    }.buttonStyle(.link)
                }
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                    ForEach(rows.prefix(expanded ? rows.count : PlanProgressPolicy.single), id: \.item.id) { value in
                        if value.item.id != rows.first?.item.id { Divider() }
                        preview(value, request: request)
                    }
                }
            }
            .id(expanded)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: UI.height)
        }
        .frame(width: UI.width, alignment: .leading)
        .padding(MistLayout.toolbarInset)
        .labelStyle(.titleAndIcon).lineLimit(nil).foregroundStyle(Ink.primary)
    }

    private func preview(_ value: PlanResume, request: Query) -> some View {
        let item = value.item
        let keys = item.documentKeys
        return VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(verbatim: value.projectLabel).font(.caption).foregroundStyle(Ink.accent)
                    .lineLimit(PlanCalendarLayout.projectLines)
                Spacer()
                Text(item.origin.label).font(.caption).foregroundStyle(Ink.secondary).fixedSize()
            }
            Text(verbatim: item.title).font(.headline).lineLimit(PlanCalendarLayout.titleLines)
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
            if let record = value.progress {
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
                    ForEach(keys, id: \.self) { key in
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
                Button(UI.edit) { open(value, request: request, action: edit) }
                Spacer(minLength: .zero)
                if let arrange {
                    Button(UI.arrange) { open(value, request: request, action: arrange) }
                }
                if let record {
                    Button(ProgressEntryUI.record) { open(value, request: request, action: record) }
                }
                if let continueTask {
                    Button(ProgressEntryUI.resume) { open(value, request: request, action: continueTask) }
                        .buttonStyle(.borderedProminent)
                        .help(PlanResume.focusFilter(filter, today: today, preferences: store.preferences) == nil
                              ? UI.local : UI.focus)
                }
            }.controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func open(_ value: PlanResume, request: Query, action: (PlanItem) -> Void) {
        guard presented else { return }
        presented = false
        guard enabled, request == query, loaded?.query == request, store.items.contains(value.item),
              value.endedAt <= .now, model?.inProgress != true, model?.omniWrites.busy != true,
              model == nil || model?.omniEnabled == request.omniEnabled,
              value.item.origin != .omniFocus || (!pending && model?.omniRefresh.requiresRefresh != true) else {
            PlanArchivePolicy.log.debug("Ignored stale task resume action")
            model?.notify(PlanArchivePolicy.stale.message)
            return
        }
        do {
            try store.checkRevision(request.generation)
            action(value.item)
        } catch { model?.notify(error.localizedDescription) }
    }

    private func load(_ request: Query) async {
        guard request == query else { return }
        presented = false
        loaded = nil
        guard request.available else { return }
        let worker = Task.detached(priority: .userInitiated) {
            [items = store.items, preferences = store.preferences, catalog = store.catalog, edges = store.dependencies] in
            let ids = try request.today.map {
                try PlanResume.matchingToday($0, items: items, preferences: preferences, filter: request.filter,
                                             catalog: catalog, enabled: request.omniEnabled)
            }
            return try PlanResume.byProject(in: items, preferences: preferences, filter: request.filter,
                                            catalog: catalog, dependencies: edges, omniEnabled: request.omniEnabled,
                                            now: .now, allowedIDs: ids, pending: request.pending)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == query, !result.isEmpty else { return }
            loaded = (request, result)
        } catch is CancellationError {
        } catch {
            PlanArchivePolicy.log.warning("Task resume unavailable for current scope")
        }
    }
}
