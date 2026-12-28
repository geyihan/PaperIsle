import SwiftUI
import IsleCore
import OSLog

private enum PartsUI {
    static let title = "分段排期", icon = "calendar.badge.clock"
    static let add = "添加时段", addIcon = "plus"
    static let split = "拆分", remove = "删除时段", removeIcon = "trash"
    static let when = "日期", start = "开始", hour = "小时", minute = "分钟"
    static let duration = "时长", end = "结束", separator = " · ", colon = ":", digits = "%02d", dash = "—"
    static let reason = "改期原因（首日变更或取消排期时必填）"
    static let save = "保存排期", override = "仍然保存", clear = "清除排期"
    static let replace = "保存后将用这些时段替换原排期。"
    static let unschedule = "保存后将清除全部时段，任务回到待排。"
    static let review = "已写入的旧日程，请在「任务与 Apple 日历」核对。"
    static let outside = "部分时段在设置的可用时间之外。"
    static let noCalendar = "未核对 Apple 日历。"
    static let staleCalendar = "日历已变化，请重新核对后保存。"
    static let full = "已排满，可拆分或缩短已有时段。"
    static let maxRows = "每项最多 \(PlanSchedulePart.maximumCount) 段。"
    static let width: CGFloat = 740, dateWidth: CGFloat = 134, clockWidth: CGFloat = 56
    static let clockPairWidth: CGFloat = 128, durationWidth: CGFloat = 96
    static let singleLine = 1
    static let previewCount = 2
    static let previewDate = Date.FormatStyle.dateTime.month().day()
    static let previewDelay = Duration.milliseconds(260)
    static let pin = "固定此段", unpin = "取消固定", locked = "lock.fill", unlocked = "lock.open"
    static let suggest = "智能改期", hide = "收起建议", weekends = "包含周末"
    static let searching = "正在核对空档…", use = "只改这段"
    static let applied = "已选建议时段，保存后生效。估时和实际用时保持不变。"
    static let none = "原日期或今天起 \(GanttSlotPlan.horizon) 天内，没有同时满足相邻分段、截止时间和剩余容量的空档。"
    static let previewHint = "只调整这段，其他时段和实际用时保持不变。"
    static let reviewUnavailable = "无法核对分段排期。"
    static func more(_ count: Int) -> String { "另有 \(count) 段" }

    static func summary(minutes: Int, estimate: Int?) -> String {
        let scheduled = "已排 " + PlanTimeModel.formatMinutes(minutes)
        guard let estimate, PlanCapacitySettings.estimatedRange.contains(estimate) else {
            return scheduled + separator + "未估时"
        }
        let difference = estimate - minutes
        return scheduled + separator + (difference < .zero ? "超出 " : "待排 ") + PlanTimeModel.formatMinutes(abs(difference))
    }
}

struct PlanPartsEditor: View {
    private struct Presentation: Identifiable {
        let draft: PlanPartsEditorDraft
        let target: UUID?
        var id: UUID { draft.id }
    }

    @ObservedObject var store: PlanStore
    let item: PlanItem
    let omniEnabled: Bool
    let saved: (PlanItem) -> Void
    @UIState private var presentation: Presentation?
    @UIState private var issue: String?

    var body: some View {
        let settings = store.preferences.effectiveCapacity
        if PlanPartsEditorDraft.allows(item, settings: settings),
           !store.items.contains(where: { $0.localParentID == item.id }) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Button(PartsUI.title, systemImage: PartsUI.icon) {
                        present()
                    }.controlSize(.small)
                    Spacer()
                    let minutes = item.scheduleParts == nil && item.plannedClock != nil
                        ? item.estimatedMinutes ?? settings.defaultBlockMinutes : item.scheduledPartMinutes
                    Text(PartsUI.summary(minutes: minutes, estimate: item.estimatedMinutes))
                        .font(.caption).monospacedDigit().foregroundStyle(Ink.secondary)
                }
                if let parts = item.scheduleParts {
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        ForEach(parts.prefix(PartsUI.previewCount)) { part in
                            HStack {
                                Text(part.day.formatted(PartsUI.previewDate))
                                Text(part.clock.label + PlannerLayout.rangeSeparator + part.endLabel)
                                Spacer()
                                Text(PlanTimeModel.formatMinutes(part.minutes))
                                if part.schedulePinned == true {
                                    Image(systemName: PartsUI.locked).help(PartsUI.pin)
                                } else {
                                    Button(PartsUI.suggest) { present(part.id) }.buttonStyle(.link)
                                }
                            }
                        }
                        if parts.count > PartsUI.previewCount {
                            Text(PartsUI.more(parts.count - PartsUI.previewCount))
                        }
                    }.font(.caption).monospacedDigit().foregroundStyle(Ink.secondary)
                }
                if let issue { Text(issue).font(.caption).foregroundStyle(.red) }
            }
            .sheet(item: $presentation) { initial in
                SegmentRescheduleSheet(store: store, omniEnabled: omniEnabled, saved: saved,
                                       draft: initial.draft, target: initial.target).id(initial.id)
            }
        }
    }

    private func present(_ id: UUID? = nil) {
        issue = nil
        do {
            let draft = try PlanPartsEditorDraft(item, version: store.generation, settings: store.preferences.effectiveCapacity)
            presentation = Presentation(draft: draft, target: id)
        }
        catch { issue = error.localizedDescription }
    }
}

struct SegmentRescheduleSheet: View {
    private typealias UI = PartsUI
    @ObservedObject var store: PlanStore
    let omniEnabled: Bool
    let saved: (PlanItem) -> Void
    @UIState var draft: PlanPartsEditorDraft
    @Environment(\.dismiss) private var dismiss
    @UIState private var issue: String?
    @UIState private var discard = false
    @UIState private var checking = false
    @UIState private var conflict: PlanPartsEditorConflicts?
    @UIState private var calendarRevision = UUID()
    @UIState private var includeCalendar = CalendarBusyFeed.enabled
    @UIState private var target: UUID?
    @UIState private var includeWeekends = false
    @UIState private var preview: SegmentRescheduleReview.Preview?
    @UIState private var selections = [UUID: SegmentRescheduleReview.Choice]()

    init(store: PlanStore, omniEnabled: Bool, saved: @escaping (PlanItem) -> Void,
         draft: PlanPartsEditorDraft, target: UUID? = nil) {
        self.store = store
        self.omniEnabled = omniEnabled
        self.saved = saved
        _draft = UIState(initialValue: draft)
        _target = UIState(initialValue: target)
    }

    private struct Scan: Equatable {
        let rows: [PlanPartsEditorDraft.Row]
        let target: UUID?
        let weekends: Bool
        let calendarRevision: UUID
        let enabled: Bool
        let suspended: Bool
    }

    private var scan: Scan {
        Scan(rows: draft.rows, target: target, weekends: includeWeekends, calendarRevision: calendarRevision,
             enabled: omniEnabled, suspended: checking || !live)
    }

    private var live: Bool {
        store.issue == nil && store.generation == draft.version && draft.zone == .current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.title).font(.title2.bold())
                Spacer()
                if let minutes = draft.minutes {
                    Text(UI.summary(minutes: minutes, estimate: draft.original.estimatedMinutes)).monospacedDigit()
                }
            }
            Text(verbatim: draft.original.title).font(.headline).lineLimit(UI.singleLine)
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Text(CalendarSyncPolicy.partsHint)
                if includeCalendar && draft.original.plannedClock != nil { Text(UI.review) }
            }.font(.callout).foregroundStyle(Ink.secondary)
            Divider()
            rows.disabled(checking)
            if draft.needsReason { TextField(UI.reason, text: $draft.reason).disabled(checking) }
            Divider()
            feedback
            footer
        }
        .padding(PlannerLayout.margin)
        .frame(width: UI.width, height: PlannerLayout.editorHeight, alignment: .topLeading)
        .interactiveDismissDisabled(checking || draft.dirty)
        .alert(TaskPanelLayout.discard, isPresented: $discard) {
            Button(TaskPanelLayout.keepEditing, role: .cancel) {}
            Button(TaskPanelLayout.confirmDiscard, role: .destructive) { dismiss() }
        }
        .onChange(of: draft) { _, _ in issue = nil; conflict = nil }
        .onChange(of: draft.rows) { _, rows in
            target = nil
            selections = selections.filter { id, choice in
                rows.first(where: { $0.id == id })?.part == choice.part
            }
        }
        .onChange(of: omniEnabled) { _, _ in calendarRevision = UUID(); conflict = nil }
        .onReceive(CalendarBusyFeed.changes) { _ in
            calendarRevision = UUID()
            includeCalendar = CalendarBusyFeed.enabled
            conflict = nil
        }
        .task(id: checking) { if checking { await checkAndSave() } }
        .task(id: scan) { await inspect(scan) }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.interval) {
                Text(UI.when).frame(width: UI.dateWidth)
                Text(UI.start).frame(width: UI.clockPairWidth)
                Text(UI.duration).frame(width: UI.durationWidth)
                Text(UI.end).frame(width: UI.clockWidth)
            }.font(.caption).foregroundStyle(Ink.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                        ForEach(draft.rows) { value in segment(value).id(value.id) }
                    }
                }
                .onChange(of: draft.rows.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
                .onChange(of: target, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
            }
            HStack {
                Button(UI.add, systemImage: UI.addIcon) {
                    do { try draft.add() }
                    catch { issue = error.localizedDescription }
                }.disabled(!draft.canAdd)
                if draft.rows.count >= PlanSchedulePart.maximumCount {
                    Text(UI.maxRows)
                } else if !draft.canAdd && draft.minutes != nil {
                    Text(UI.full)
                } else if draft.rows.isEmpty && draft.original.scheduleParts != nil {
                    Text(UI.unschedule)
                } else if draft.original.scheduleParts == nil && draft.original.planned != nil {
                    Text(UI.replace)
                }
            }.font(.callout)
        }
    }

    private func segment(_ value: PlanPartsEditorDraft.Row) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            PartsRow(row: binding(for: value), taskPinned: draft.original.schedulePinned == true,
                     selected: target == value.id) {
                target = target == value.id ? nil : value.id
            } split: {
                do { try draft.split(value.id) }
                catch { issue = error.localizedDescription }
            } remove: {
                draft.rows.removeAll { $0.id == value.id }
            }
            if let detail = (conflict ?? preview?.conflicts)?.detail(for: value.id) {
                Text(verbatim: detail).font(.caption).foregroundStyle(.orange).monospacedDigit()
            }
            if target == value.id { suggestions(for: value) }
        }
    }

    private func suggestions(for row: PlanPartsEditorDraft.Row) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(UI.previewHint).foregroundStyle(Ink.secondary)
                Spacer()
                Toggle(UI.weekends, isOn: $includeWeekends).toggleStyle(.checkbox)
            }
            if let preview {
                if let issue = preview.issue {
                    Text(verbatim: issue).foregroundStyle(.orange)
                } else if preview.choices.isEmpty {
                    Text(UI.none).foregroundStyle(Ink.secondary)
                } else {
                    ForEach(preview.choices) { choice in
                        HStack {
                            Text(choice.part.day.formatted(.dateTime.month().day().weekday()))
                            Text(choice.part.clock.label + PlannerLayout.rangeSeparator + choice.part.endLabel)
                            Spacer()
                            Button(UI.use) { apply(choice, to: row) }
                                .disabled(choice.part.id != row.id || !live)
                        }.monospacedDigit()
                    }
                }
            } else {
                ProgressView(UI.searching).controlSize(.small)
            }
        }
        .font(.callout)
        .padding(.horizontal, MistLayout.interval)
        .padding(.vertical, MistLayout.gap)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: MistLayout.sidebarRadius))
    }

    private func apply(_ choice: SegmentRescheduleReview.Choice, to row: PlanPartsEditorDraft.Row) {
        guard live, !checking, target == row.id, choice.part.id == row.id,
              let index = draft.rows.firstIndex(of: row), row.schedulePinned != true,
              choice.configuration == CalendarBusyFeed.settings(), choice.omniEnabled == omniEnabled,
              let span = try? choice.part.interval(), span.start >= .now else {
            issue = SegmentReschedulePlan.stale.message
            return
        }
        selections[row.id] = choice
        draft.rows[index] = .init(choice.part)
        target = nil
        PlanArchivePolicy.log.debug("Single segment suggestion applied to draft")
    }

    private func inspect(_ request: Scan) async {
        preview = nil
        guard !request.suspended, !request.rows.isEmpty else { return }
        do {
            if request.target == nil { try await Task.sleep(for: UI.previewDelay) }
            try Task.checkCancellation()
            guard request == scan else { return }
            let review = SegmentRescheduleReview(store: store, draft: draft, omniEnabled: omniEnabled)
            let worker = Task.detached(priority: .userInitiated) {
                try review.preview(target: request.target, includeWeekends: request.weekends)
            }
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard request == scan else { return }
            guard review.current else { throw Problem(UI.staleCalendar) }
            preview = result
        } catch {
            guard !Task.isCancelled, request == scan else { return }
            if request.target != nil {
                target = nil
                issue = (error as? Problem)?.message ?? UI.reviewUnavailable
            }
        }
    }

    /// Delayed picker callbacks after a deletion must never index another row.
    private func binding(for row: PlanPartsEditorDraft.Row) -> Binding<PlanPartsEditorDraft.Row> {
        Binding(get: { draft.rows.first { $0.id == row.id } ?? row }, set: { value in
            guard value.id == row.id, let index = draft.rows.firstIndex(where: { $0.id == row.id }) else { return }
            draft.rows[index] = value
        })
    }

    @ViewBuilder private var feedback: some View {
        if !live {
            Text(PlanArchivePolicy.stale.message).foregroundStyle(.orange)
        } else if let issue {
            Text(issue).foregroundStyle(.red)
        } else if draft.minutes == nil {
            Text(PlanPartsEditorDraft.invalid.message).foregroundStyle(.red)
        } else if checking {
            ProgressView(PlannerTimeCheck.checking).controlSize(.small)
        } else if let warning = conflict?.warning {
            Text(warning + MeetingSchedule.detail).foregroundStyle(.orange)
        } else if preview?.conflicts.incomplete == true {
            Text(MeetingSchedule.unknown).foregroundStyle(.orange)
        } else {
            HStack {
                if !selections.isEmpty { Text(UI.applied).foregroundStyle(Ink.secondary) }
                if draft.outsideWindow { Text(UI.outside).foregroundStyle(.orange) }
                if !includeCalendar { Text(UI.noCalendar).foregroundStyle(Ink.secondary) }
            }.font(.caption)
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button(PlannerLayout.cancel) {
                checking = false
                if draft.dirty { discard = true } else { dismiss() }
            }.keyboardShortcut(.cancelAction)
            Button(conflict != nil ? UI.override : (draft.rows.isEmpty ? UI.clear : UI.save)) {
                checking = true
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!live || !draft.changed || draft.minutes == nil || checking)
        }
    }

    /// Recheck on explicit override, too. Changed conflicts need a new decision.
    private func checkAndSave() async {
        defer { if !Task.isCancelled { checking = false } }
        issue = nil
        do {
            guard live else { throw PlanArchivePolicy.stale }
            let input = draft
            let parts = try input.checkedParts()
            let review = SegmentRescheduleReview(store: store, draft: input, omniEnabled: omniEnabled)
            let revision = calendarRevision, approved = selections
            let worker = Task.detached(priority: .userInitiated) {
                let changed = parts.filter { input.original.scheduleParts?.contains($0) != true }
                let target = changed.dropFirst().isEmpty ? changed.first?.id : nil
                let conflicts = try review.conflicts(parts, only: target)
                let lags = try review.recheck(approved, parts: parts)
                return (conflicts, lags)
            }
            let (result, lags) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                        onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard checking else { return }
            guard live, input == draft, review.omniEnabled == omniEnabled else { throw PlanArchivePolicy.stale }
            guard revision == calendarRevision, review.current else { throw Problem(UI.staleCalendar) }
            if !approved.isEmpty {
                guard !review.configuration.enabled || CalendarBusyFeed.readable,
                      approved.values.allSatisfy({ $0.id >= .now }) else { throw SegmentReschedulePlan.stale }
            }
            if result.warning != nil && result != conflict {
                conflict = result
                return
            }
            let updated = try store.saveScheduleParts(parts, for: input.original, version: input.version,
                                                      reason: input.needsReason ? input.reason.clean : "",
                                                      checking: lags)
            dismiss()
            saved(updated)
        } catch {
            guard !Task.isCancelled else { return }
            PlanArchivePolicy.log.notice("Segment edit rejected, draft retained")
            conflict = nil
            issue = error.localizedDescription
        }
    }
}

private struct PartsRow: View {
    private typealias UI = PartsUI
    @Binding var row: PlanPartsEditorDraft.Row
    let taskPinned: Bool
    let selected: Bool
    let suggest: () -> Void
    let split: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            DatePicker(UI.when, selection: $row.day, in: PlanPolicy.earliest...PlanPolicy.latest,
                       displayedComponents: .date)
                .labelsHidden().frame(width: UI.dateWidth)
            HStack(spacing: MistLayout.compact) {
                picker(UI.hour, maximum: PlanClock.maxHour, value: Binding(get: { row.clock.hour }, set: {
                    row.clock = PlanClock(hour: $0, minute: row.clock.minute)
                }))
                Text(UI.colon)
                picker(UI.minute, maximum: PlanClock.maxMinute, value: Binding(get: { row.clock.minute }, set: {
                    row.clock = PlanClock(hour: row.clock.hour, minute: $0)
                }))
            }.frame(width: UI.clockPairWidth)
            HStack(spacing: MistLayout.gap) {
                TextField(UI.duration, text: $row.duration).multilineTextAlignment(.trailing)
                Text(UI.minute)
            }.frame(width: UI.durationWidth)
            Text(row.part?.endLabel ?? UI.dash).frame(width: UI.clockWidth)
            let pinned = row.schedulePinned == true
            let hint = pinned ? UI.unpin : UI.pin
            Button(hint, systemImage: pinned ? UI.locked : UI.unlocked) {
                row.schedulePinned = pinned ? (taskPinned ? false : nil) : true
            }
            .labelStyle(.iconOnly).help(hint)
            Button(selected ? UI.hide : UI.suggest, action: suggest)
                .disabled(pinned || taskPinned || row.part == nil)
            Button(UI.split, action: split).disabled((row.part?.minutes ?? .zero) <= PlanSchedulePart.minutesRange.lowerBound)
            Button(UI.remove, systemImage: UI.removeIcon, action: remove).labelStyle(.iconOnly).help(UI.remove)
        }.monospacedDigit()
    }

    private func picker(_ name: String, maximum: Int, value: Binding<Int>) -> some View {
        Picker(name, selection: value) {
            ForEach(Int.zero...maximum, id: \.self) { Text(String(format: UI.digits, $0)).tag($0) }
        }.labelsHidden().frame(width: UI.clockWidth)
    }
}
