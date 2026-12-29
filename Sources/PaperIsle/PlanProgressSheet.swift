import SwiftUI
import OSLog
import IsleCore

struct PlanProgressDraft {
    var summary = ""
    var next = ""
    var includeTime = false
    var complete = false
    var interval = PlanWorkLogViewDraft(now: .now)
    var editing: PlanProgress?

    var changed: Bool {
        summary != (editing?.summary ?? "") || next != (editing?.next ?? "") || includeTime || complete
    }

    var ready: Bool {
        changed && (includeTime || !summary.clean.isEmpty || !next.clean.isEmpty)
    }

    mutating func select(_ entry: PlanProgress?) {
        guard !changed else { return }
        editing = entry
        summary = entry?.summary ?? ""
        next = entry?.next ?? ""
    }

    @MainActor
    func session(now: Date, active: FocusSessionState?) throws -> PlanWorkSession? {
        guard includeTime else { return nil }
        guard editing == nil else { throw PlanProgressPolicy.invalid }
        let input = try interval.session(now: now)
        guard active?.conflicts(with: input) != true else { throw WorkLogUI.unfinished }
        return input
    }
}

/// All navigation is performed only after validating the source and leaving
/// the editor. A failed reservation can never replay the work transaction.
struct PlanProgressSheet: View {
    private enum UI {
        static let progress = "记录进展", edit = "修改进展", new = "新记录", close = "关闭", cancel = "取消"
        static let latest = "上次进展", note = "任务备注", total = "累计投入", details = "任务详情"
        static let history = "查看进展记录", change = "修改文字", save = "保存", reserve = "保存并安排下次"
        static let done = "同时完成任务", timeOnly = "只保存本次用时，进展记录保持不变。"
        static let external = "进展与实际用时只保存在本机。完成任务请单独确认。"
        static let markdown = "完成状态只保存在计划中心，原文保持不变。"
        static let editHint = "只修改文字，原记录日期和实际用时保持不变。"
        static let discard = "放弃未保存的进展？", abandon = "放弃更改"
        static let files = "关联资料", file = "doc.text", show = "预览", open = "打开原文"
        static let width: CGFloat = 508, height: CGFloat = 522
        static let titleLines = 2, previewLines = 3
        static let stamp = Desktop.dateFormat.year().hour().minute()
    }

    @ObservedObject var model: Workspace
    let request: PlanProgressRequest
    var saved: (PlanItem) -> Void = { _ in }
    var arrange: ((PlanItem) -> Void)? = nil
    var detail: ((PlanItem) -> Void)? = nil
    var reveal: ((PlanItem) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft = PlanProgressDraft()
    @UIState private var busy = false
    @UIState private var discard = false
    @UIState private var error: String?
    @UIState private var history = false
    @UIState private var preview: TaskMaterial?

    private var item: PlanItem { request.item }
    private var store: PlanStore { model.plans }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(draft.editing == nil ? UI.progress : UI.edit).font(.title3.weight(.semibold))
                Spacer()
                if let detail {
                    Button(UI.details) { leave { detail(item) } }.disabled(draft.changed)
                }
            }
            Text(verbatim: item.title).font(.headline).lineLimit(UI.titleLines)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                    overview
                    if !item.documentKeys.isEmpty { materials }
                    Divider()
                    if let editing = draft.editing {
                        HStack {
                            Text(editing.date.formatted(UI.stamp))
                            Spacer()
                            Button(UI.new) { draft.select(nil) }.disabled(draft.changed)
                        }
                        Text(UI.editHint).font(.caption).foregroundStyle(Ink.secondary)
                    }
                    PlanProgressFields(summary: $draft.summary, next: $draft.next,
                                       includeTime: $draft.includeTime, start: $draft.interval.start,
                                       end: $draft.interval.end, editing: draft.editing != nil)
                    options
                }
                .padding(.horizontal, MistLayout.gap)
                .padding(.vertical, MistLayout.gap)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Divider()
            controls
        }
        .padding(PlannerLayout.margin)
        .frame(width: UI.width, height: UI.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .disabled(busy)
        .interactiveDismissDisabled(draft.changed || busy)
        .alert(UI.discard, isPresented: $discard) {
            Button(UI.abandon, role: .destructive) { dismiss() }
            Button(UI.cancel, role: .cancel) {}
        }
    }

    @ViewBuilder private var overview: some View {
        HStack {
            Text(UI.total)
            Text(PlanWorkFormat.duration(item.actualSeconds)).foregroundStyle(Ink.accent).monospacedDigit()
            Spacer()
            if let step = PlanNextStep(item: item, now: .now, catalog: model.omniEnabled ? store.catalog : nil,
                                       settings: store.preferences.effectiveCapacity) {
                PlanNextStepView(step: step, showProgress: false, showReminder: true, perform: nil)
            }
        }
        if let log = item.progressLog {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                if let latest = item.latestProgress {
                    if !latest.summary.isEmpty { line(latest.reviewLabel ?? UI.latest, latest.summary) }
                    if !latest.next.isEmpty { line(latest.reviewLabel ?? PlanProgressPolicy.next, latest.next) }
                } else if !item.note.isEmpty {
                    line(UI.note, item.note)
                }
                DisclosureGroup(UI.history, isExpanded: $history) {
                    if history {
                        ForEach(log.entries.reversed()) { row in
                            VStack(alignment: .leading, spacing: MistLayout.gap) {
                                HStack {
                                    Text(row.date.formatted(UI.stamp)).monospacedDigit()
                                    Spacer()
                                    if row.reviewedPart == nil {
                                        Button(UI.change) {
                                            draft.select(row)
                                            history = false
                                            error = nil
                                        }.disabled(draft.changed)
                                    }
                                }
                                if !row.summary.isEmpty {
                                    line(row.reviewLabel ?? PlanProgressPolicy.summary, row.summary, compact: false)
                                }
                                if !row.next.isEmpty {
                                    line(row.reviewLabel ?? PlanProgressPolicy.next, row.next, compact: false)
                                }
                                Divider()
                            }
                        }
                    }
                }
            }
        } else if !item.note.isEmpty {
            line(UI.note, item.note)
        }
    }

    private func line(_ title: String, _ value: String, compact: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
            Text(title).foregroundStyle(Ink.secondary).fixedSize()
            Text(verbatim: value).lineLimit(compact ? UI.previewLines : nil).textSelection(.enabled)
        }
        .font(.callout)
    }

    private var materials: some View {
        DisclosureGroup(UI.files) {
            ForEach(item.documentKeys, id: \.self) { key in
                let entry = model.materialEntry(key)
                let anchor = item.key == key ? item.anchor : item.materials?.first(where: { $0.key == key })?.anchor
                HStack {
                    Image(systemName: UI.file)
                    Text(verbatim: entry?.doc.title ?? MaterialPolicy.unavailable)
                        .lineLimit(PlanProgressPolicy.single).truncationMode(.middle)
                    Spacer()
                    Button(UI.show) { preview = TaskMaterial(key: key, anchor: anchor) }
                    Button(UI.open) {
                        guard let entry else { return }
                        open(entry, anchor: anchor)
                    }.disabled(draft.changed)
                }
                .disabled(entry == nil || model.inProgress)
            }
        }
        .popover(item: $preview) { link in
            if let entry = model.materialEntry(link.key), model.isTaskSourceCurrent(entry) {
                MaterialPreview(entry: entry, quote: link.anchor?.quote, canOpen: false, model: model)
            } else { Text(MaterialPolicy.unavailable).padding() }
        }
    }

    @ViewBuilder private var options: some View {
        if draft.includeTime, let value = try? draft.interval.session(now: .now) {
            HStack {
                Text(PlanWorkFormat.duration(value.seconds)).monospacedDigit().foregroundStyle(Ink.accent)
                if draft.summary.clean.isEmpty && draft.next.clean.isEmpty {
                    Text(UI.timeOnly).font(.caption).foregroundStyle(Ink.secondary)
                }
            }
        }
        if item.origin == .omniFocus {
            Text(UI.external).font(.caption).foregroundStyle(Ink.secondary)
        } else if item.isUnfinished && draft.editing == nil {
            Toggle(UI.done, isOn: $draft.complete).toggleStyle(.checkbox)
            if draft.complete && item.origin == .markdown {
                Text(UI.markdown).font(.caption).foregroundStyle(Ink.secondary)
            }
        }
    }

    private var controls: some View {
        HStack {
            Button(UI.close) {
                if draft.changed { discard = true } else { dismiss() }
            }.keyboardShortcut(.cancelAction)
            Spacer()
            if let arrange, draft.editing == nil, item.isUnfinished && !draft.complete {
                Button(UI.reserve) { commit(then: arrange) }.disabled(!draft.ready)
            }
            Button(UI.save) { commit(then: nil) }.themedPrimary().disabled(!draft.ready)
        }
    }

    private func checkCurrent() throws {
        guard !busy, !model.inProgress, !model.omniWrites.busy, store.items.contains(item),
              item.origin != .omniFocus || !model.omniRefresh.requiresRefresh,
              PlanProgressRequest.eligible(item, omniEnabled: model.omniEnabled, catalog: store.catalog)
        else { throw PlanProgressPolicy.stale }
        try store.checkRevision(request.version)
    }

    private func leave(_ action: () throws -> Void) {
        guard !draft.changed else { return }
        do {
            try checkCurrent()
            try action()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func open(_ entry: Entry, anchor: Clipping?) {
        leave {
            guard item.documentKeys.contains(entry.id), model.isTaskSourceCurrent(entry) else {
                throw ExistingTaskLink.staleDocument
            }
            let target = item.key == entry.id ? item : PlanItem(title: entry.doc.title, key: entry.id, anchor: anchor)
            if let reveal { reveal(target) }
            else { try model.revealPlan(target) }
        }
    }

    private func commit(then action: ((PlanItem) -> Void)?) {
        guard draft.ready, !busy else { return }
        do {
            try checkCurrent()
            busy = true
            let now = Date.now
            let time = try draft.session(now: now, active: model.focusSession)
            let updated = try store.recordProgress(request, summary: draft.summary, next: draft.next, session: time,
                                                   editing: draft.editing?.id, complete: draft.complete,
                                                   omniEnabled: model.omniEnabled, now: now)
            saved(updated)
            action?(updated)
            dismiss()
        } catch {
            busy = false
            self.error = error.localizedDescription
            PlanArchivePolicy.log.notice("Progress change rejected, input retained")
        }
    }
}
