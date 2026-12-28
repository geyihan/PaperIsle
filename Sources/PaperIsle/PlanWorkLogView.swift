import IsleCore
import OSLog
import SwiftUI

private enum WorkLogUI {
    static let width: CGFloat = 520
    static let height: CGFloat = 456
    static let single = 1
    static let title = "实际用时", detail = "明细与补录…", close = "关闭"
    static let manual = "手动补录", focus = "专注", add = "保存补录"
    static let start = "开始", end = "结束", empty = "还没有用时记录"
    static let hint = "只记录实际投入的时间。排期和日历占用不会自动计入。"
    static let legacy = "历史累计 · 未归日", undated = "未归日"
    static let historyHint = "未归日的时间仅计入累计用时。补录时请避开已经记录的时间。"
    static let remove = "撤销记录", cancel = "取消", confirm = "撤销这次用时记录？"
    static let invalid = Problem("结束时间需要晚于开始时间。")
    static let unfinished = Problem("补录与未保存的专注冲突，请先保存专注或调整补录时间。")
    static let future = Problem("只能补录已经结束的时段。")
    static let dates = PlanPolicy.earliest...PlanPolicy.latest
    static let stamp = TaskPanelLayout.date.year().second()
    static let time = Date.FormatStyle.dateTime.hour().minute().second().locale(stamp.locale)

    static func label(_ session: PlanWorkSession) -> String {
        session.kind == .focus ? focus : manual
    }

    static func range(_ span: PlanWorkSpan) -> String {
        let sameDay = PlanPolicy.calendar.isDate(span.start, inSameDayAs: span.end)
        return span.start.formatted(stamp) + PlannerLayout.rangeSeparator + span.end.formatted(sameDay ? time : stamp)
    }

    static func summary(_ count: Int) -> String { "查看 \(count) 个时段" }

    static func confirmation(_ session: PlanWorkSession, edited: Bool) -> String {
        let when = session.spans.first?.start.formatted(stamp) ?? undated
        let amount = PlanWorkFormat.duration(session.seconds)
        let message = "\(when) · \(label(session))\n将扣除这次记录的全部用时（\(amount)）。其他记录和排期保留。"
        return edited ? message + "\n当前填写的补录时间将被放弃。" : message
    }
}

/// DatePicker hides seconds. Keep the minute the user can see and preserve
/// the absolute instant through midnight and repeated local clock hours.
struct PlanWorkLogViewDraft: Equatable {
    private let id = UUID()
    var start: Date
    var end: Date

    init(now: Date) {
        let last = (try? Self.minute(now)) ?? PlanPolicy.earliest
        end = last
        let offset = TimeInterval(PlanCapacitySettings.defaultBlock * PlanWorkPolicy.secondsPerMinute)
        start = max(PlanPolicy.earliest, last.addingTimeInterval(-offset))
    }

    private static func minute(_ date: Date) throws -> Date {
        try PlanPolicy.validateDate(date)
        guard let minute = PlanPolicy.calendar.dateInterval(of: .minute, for: date)?.start else {
            throw WorkLogUI.invalid
        }
        try PlanPolicy.validateDate(minute)
        return minute
    }

    func session(now: Date) throws -> PlanWorkSession {
        try PlanPolicy.validateDate(now)
        let first = try Self.minute(start)
        let last = try Self.minute(end)
        guard last > first else { throw WorkLogUI.invalid }
        guard last <= now else { throw WorkLogUI.future }
        let session = PlanWorkSession(id: id, kind: .manual, spans: [PlanWorkSpan(start: first, end: last)])
        try session.validate()
        return session
    }

    static func legacySeconds(for item: PlanItem) -> Int {
        guard let log = item.workLog else { return item.actualSeconds }
        return (try? PlanWorkPolicy.legacySeconds(log.legacyMinutes)) ?? .zero
    }
}

private struct WorkLogRequest: Identifiable {
    let id = UUID()
    let original: PlanItem
    let sessions: [PlanWorkSession]
    let total, legacy: Int
    let hasUndated: Bool

    init(_ item: PlanItem) {
        original = item
        total = item.actualSeconds
        let previous = PlanWorkLogViewDraft.legacySeconds(for: item)
        legacy = previous
        hasUndated = (item.workLog?.undatedSeconds ?? previous) > .zero
        sessions = (item.workLog?.sessions ?? []).sorted {
            ($0.spans.last?.end ?? .distantPast) > ($1.spans.last?.end ?? .distantPast)
        }
    }
}

struct PlanWorkLogView: View {
    @ObservedObject var store: PlanStore
    let item: PlanItem
    let saved: (PlanItem) -> Void
    let active: @MainActor () -> FocusSessionState?
    @UIState private var request: WorkLogRequest?

    var body: some View {
        HStack(spacing: MistLayout.gap) {
            Text(WorkLogUI.title)
            Text(PlanWorkFormat.duration(item.actualSeconds)).monospacedDigit().foregroundStyle(Ink.accent)
            Spacer(minLength: .zero)
            Button(WorkLogUI.detail) {
                guard request == nil, store.issue == nil, store.items.contains(item) else { return }
                request = WorkLogRequest(item)
            }
            .controlSize(.small).disabled(store.issue != nil)
        }
        .font(.callout)
        .sheet(item: $request) { selection in
            WorkLogSheet(store: store, request: selection, saved: saved, active: active)
        }
    }
}

private struct WorkLogSheet: View {
    private typealias UI = WorkLogUI
    @ObservedObject var store: PlanStore
    let request: WorkLogRequest
    let saved: (PlanItem) -> Void
    let active: @MainActor () -> FocusSessionState?
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft = PlanWorkLogViewDraft(now: .now)
    @UIState private var edited = false
    @UIState private var removal: PlanWorkSession?
    @UIState private var busy = false
    @UIState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Text(UI.title).font(.title3.weight(.semibold))
                Spacer()
                Text(PlanWorkFormat.duration(request.total)).font(.headline).monospacedDigit()
            }
            Text(verbatim: request.original.title).lineLimit(UI.single).truncationMode(.middle)
            Divider()
            history
            Divider()
            entry
            if let issue {
                Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(UI.close) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(UI.add) {
                    commit { item, version in
                        let input = try draft.session(now: .now)
                        if let focus = active(), focus.conflicts(with: input) { throw UI.unfinished }
                        return try store.recordWork(input, for: item, version: version)
                    }
                }.themedPrimary()
            }
        }
        .padding(PlannerLayout.margin).frame(width: UI.width, height: UI.height)
        .disabled(busy).interactiveDismissDisabled(busy).mistSheet().foregroundStyle(Ink.primary)
        .onChange(of: draft) { _, _ in
            edited = true
            issue = nil
        }
        .alert(item: $removal) { session in
            Alert(title: Text(UI.confirm), message: Text(UI.confirmation(session, edited: edited)),
                  primaryButton: .destructive(Text(UI.remove)) {
                      commit { item, version in
                          try store.removeWork(session.id, for: item, version: version)
                      }
                  },
                  secondaryButton: .cancel(Text(UI.cancel)))
        }
    }

    private var history: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                if request.sessions.isEmpty && request.legacy == .zero {
                    Text(UI.empty).foregroundStyle(Ink.secondary)
                }
                if request.legacy > .zero {
                    LabeledContent(UI.legacy, value: PlanWorkFormat.duration(request.legacy))
                }
                ForEach(request.sessions) { session in
                    row(session)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, MistLayout.gap)
        }
    }

    private func row(_ session: PlanWorkSession) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
            HStack {
                Text(UI.label(session)).font(.headline)
                Text(PlanWorkFormat.duration(session.seconds)).monospacedDigit()
                Spacer()
                Button(UI.remove) { removal = session }.controlSize(.small)
            }
            if session.spans.count > UI.single {
                DisclosureGroup(UI.summary(session.spans.count)) {
                    LazyVStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                        ForEach(session.spans.indices, id: \.self) { index in
                            Text(UI.range(session.spans[index])).monospacedDigit()
                        }
                    }
                }.font(.callout).foregroundStyle(Ink.secondary)
            } else if let span = session.spans.first {
                Text(UI.range(span)).monospacedDigit().font(.callout).foregroundStyle(Ink.secondary)
            }
            if session.undatedSeconds > .zero {
                LabeledContent(UI.undated, value: PlanWorkFormat.duration(session.undatedSeconds))
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
        }
    }

    private var entry: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(UI.manual).font(.headline)
                Spacer()
                if let preview = try? draft.session(now: .now) {
                    Text(PlanWorkFormat.duration(preview.seconds)).monospacedDigit().foregroundStyle(Ink.accent)
                }
            }
            DatePicker(UI.start, selection: $draft.start, in: UI.dates, displayedComponents: [.date, .hourAndMinute])
            DatePicker(UI.end, selection: $draft.end, in: UI.dates, displayedComponents: [.date, .hourAndMinute])
            Text(request.hasUndated ? UI.historyHint : UI.hint)
                .font(.caption).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func commit(_ change: (PlanItem, UUID) throws -> PlanItem) {
        guard !busy else { return }
        busy = true
        do {
            // A background refresh can replace a recurring task with its next occurrence.
            // Only allow a fresh generation if the complete selected record is unchanged.
            guard store.issue == nil else { throw PlanArchivePolicy.unavailable }
            guard store.items.contains(request.original) else { throw PlanArchivePolicy.stale }
            let updated = try change(request.original, store.generation)
            dismiss()
            saved(updated)
        } catch {
            PlanArchivePolicy.log.notice("Actual time change rejected in inspector, input retained")
            issue = error.localizedDescription
            busy = false
        }
    }
}
