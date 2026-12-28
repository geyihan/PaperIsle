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
    static let width: CGFloat = 630, dateWidth: CGFloat = 134, clockWidth: CGFloat = 56
    static let clockPairWidth: CGFloat = 128, durationWidth: CGFloat = 96
    static let singleLine = 1
    static let previewCount = 2
    static let previewDate = Date.FormatStyle.dateTime.month().day()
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
    @ObservedObject var store: PlanStore
    let item: PlanItem
    let omniEnabled: Bool
    let saved: (PlanItem) -> Void
    @UIState private var draft: PlanPartsEditorDraft?
    @UIState private var issue: String?

    var body: some View {
        let settings = store.preferences.effectiveCapacity
        if PlanPartsEditorDraft.allows(item, settings: settings),
           !store.items.contains(where: { $0.localParentID == item.id }) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Button(PartsUI.title, systemImage: PartsUI.icon) {
                        issue = nil
                        do { draft = try PlanPartsEditorDraft(item, version: store.generation, settings: settings) }
                        catch { issue = error.localizedDescription }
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
                            }
                        }
                        if parts.count > PartsUI.previewCount {
                            Text(PartsUI.more(parts.count - PartsUI.previewCount))
                        }
                    }.font(.caption).monospacedDigit().foregroundStyle(Ink.secondary)
                }
                if let issue { Text(issue).font(.caption).foregroundStyle(.red) }
            }
            .sheet(item: $draft) { initial in
                PartsSheet(store: store, omniEnabled: omniEnabled, saved: saved, draft: initial)
                    .id(initial.id)
            }
        }
    }
}

private struct PartsSheet: View {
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

    private var live: Bool {
        store.issue == nil && store.generation == draft.version && draft.zone == .current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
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
                if draft.original.plannedClock != nil { Text(UI.review) }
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
        .onChange(of: omniEnabled) { _, _ in calendarRevision = UUID(); conflict = nil }
        .onReceive(CalendarBusyFeed.changes) { _ in
            calendarRevision = UUID()
            includeCalendar = CalendarBusyFeed.enabled
            conflict = nil
        }
        .task(id: checking) { if checking { await checkAndSave() } }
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
                        ForEach(draft.rows) { value in
                            PartsRow(row: binding(for: value)) {
                                do { try draft.split(value.id) }
                                catch { issue = error.localizedDescription }
                            } remove: {
                                draft.rows.removeAll { $0.id == value.id }
                            }
                            .id(value.id)
                        }
                    }
                }
                .onChange(of: draft.rows.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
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
        } else {
            HStack {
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
            let items = store.items, preferences = store.preferences, dependencies = store.dependencies
            let enabled = omniEnabled, catalog = enabled ? store.catalog : nil
            let configuration = CalendarBusyFeed.settings(), revision = calendarRevision
            let mirrors = CalendarMirrorIndex.current.revision
            let worker = Task.detached(priority: .userInitiated) {
                try PlanPartsEditorConflicts.check(original: input.original, parts: parts, version: input.version,
                    items: items, preferences: preferences, catalog: catalog, dependencies: dependencies,
                    omniEnabled: enabled, calendarEnabled: configuration.enabled)
            }
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard checking else { return }
            guard live, input == draft, enabled == omniEnabled else { throw PlanArchivePolicy.stale }
            guard revision == calendarRevision, configuration == CalendarBusyFeed.settings(),
                  mirrors == CalendarMirrorIndex.current.revision else { throw Problem(UI.staleCalendar) }
            if result.warning != nil && result != conflict {
                conflict = result
                return
            }
            let updated = try store.saveScheduleParts(parts, for: input.original, version: input.version,
                                                      reason: input.needsReason ? input.reason.clean : "")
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
