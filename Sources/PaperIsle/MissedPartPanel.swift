import IsleCore
import SwiftUI

/// Only elapsed segments belonging to this report day can be reviewed.
/// The command reconstructs the review against the current clock and revision.
struct MissedPartButton: View {
    private enum UI {
        static let review = "核对时段…"
        static let locked = "所选日期已过的时段均已固定。如需补排，请先核对固定设置。"
        static let pinned = "已固定"
        static let active = "当前分段尚未结束，请结束后再核对。"
    }

    let item: PlanItem
    let day: Date
    let open: (PlanSchedulePart) -> Void

    var body: some View {
        TimelineView(.everyMinute) { context in
            let parts = elapsed(at: context.date)
            let unlocked = parts.filter { $0.schedulePinned != true }
            if !parts.isEmpty {
                if unlocked.isEmpty {
                    Text(UI.pinned).font(.caption).foregroundStyle(Ink.secondary).help(UI.locked)
                } else if (try? PlanRemainder(item: item, now: context.date).active) != false {
                    Button(UI.review) {}.disabled(true).help(UI.active)
                } else if let only = unlocked.first, unlocked.count == PlanProgressPolicy.single {
                    Button(UI.review) { open(only) }.help(MissedPartPanel.range(only))
                } else {
                    Menu(UI.review) {
                        ForEach(unlocked) { part in
                            Button(MissedPartPanel.range(part)) { open(part) }
                        }
                    }.fixedSize()
                }
            }
        }
    }

    private func elapsed(at now: Date) -> [PlanSchedulePart] {
        guard let parts = item.scheduleParts, parts.count <= PlanSchedulePart.maximumCount else { return [] }
        return parts.filter { part in
            guard part.uses(.current), PlanPolicy.calendar.isDate(part.day, inSameDayAs: day),
                  let span = try? part.interval() else { return false }
            return span.end <= now
        }
    }
}

/// This confirmation commits a local disposition. Booking replacement time
/// is a separate explicit confirmation in the existing smart-scheduling panel.
struct MissedPartPanel: View {
    private enum Outcome: String, CaseIterable, Identifiable {
        case skipped = "未执行"
        case partial = "部分完成"
        case completed = "已完成"
        var id: Self { self }
    }

    private enum UI {
        static let title = "核对已过时段", outcome = "执行情况"
        static let original = "原计划", actual = "此段已记录", future = "后续安排"
        static let extra = "再补录一段实际用时", recorded = "沿用已有用时，不重复计入。"
        static let choose = "请选择实际执行情况。没有记录用时的时段也可能已执行。"
        static let preserve = "核对后把原时段存入进展记录，释放该段排期。其他时段保留。补排需另行确认，返回或撤销补排不会撤销本次核对。"
        static let complete = "确认后在本机完成整项任务，保留原有分段和用时。不会修改 Markdown 原文。"
        static let none = "没有后续安排"
        static let fullyRecorded = "此段已记满。任务仍需继续时保留原段，按剩余工作量补排。"
        static let pin = "固定"
        static let cancel = "暂不处理", confirm = "保存核对", done = "确认完成整项任务"
        static let changed = "计划已变化，请返回收尾重新核对。"
        static let selected = "largecircle.fill.circle", unselected = "circle"
        static let titleLines = 2
        static let intervalDivisor = 2
        static let seconds = Int.zero...PlanWorkPolicy.secondsPerMinute
        static func seconds(_ name: String, value: Int) -> String {
            "\(name) · 原时段起点后 \(value) 秒"
        }
    }

    let request: MissedPartReview
    let current: Bool
    let submit: (MissedPartReview.Choice) throws -> Void
    let cancel: () -> Void
    @UIState private var outcome: Outcome?
    @UIState private var addTime = false
    @UIState private var draft: PlanWorkLogViewDraft
    @UIState private var startSecond = Int.zero
    @UIState private var endSecond = PlanWorkPolicy.secondsPerMinute / UI.intervalDivisor
    @UIState private var issue: String?

    init(request: MissedPartReview, current: Bool,
         submit: @escaping (MissedPartReview.Choice) throws -> Void, cancel: @escaping () -> Void) {
        self.request = request
        self.current = current
        self.submit = submit
        self.cancel = cancel
        var input = PlanWorkLogViewDraft(now: request.interval.end)
        input.start = request.interval.start
        let half = request.part.minutes / UI.intervalDivisor
        input.end = request.interval.start.addingTimeInterval(TimeInterval(half * PlanWorkPolicy.secondsPerMinute))
        _draft = State(initialValue: input)
    }

    static func range(_ part: PlanSchedulePart) -> String {
        WeekPolicy.key(part.day) + PlanCalendarLayout.separator + part.clock.label +
            PlannerLayout.rangeSeparator + part.endLabel
    }

    private var future: [PlanSchedulePart] {
        (request.item.scheduleParts ?? []).filter { part in
            guard let span = try? part.interval() else { return false }
            return span.start > request.reference
        }
    }

    private var full: Bool {
        request.existingSeconds >= request.part.minutes * PlanWorkPolicy.secondsPerMinute
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.title).font(.title3.weight(.semibold))
            Text(verbatim: request.item.title).font(.headline).lineLimit(UI.titleLines)
            HStack {
                Text(UI.original)
                Text(verbatim: Self.range(request.part)).monospacedDigit()
                Spacer()
                Text(UI.actual)
                Text(PlanWorkFormat.duration(request.existingSeconds)).foregroundStyle(Ink.accent)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                    HStack {
                        ForEach(Outcome.allCases) { option in
                            Button {
                                issue = nil
                                outcome = option
                            } label: {
                                Label(option.rawValue, systemImage: outcome == option ? UI.selected : UI.unselected)
                            }
                            .disabled((option == .skipped && request.hasRecordedTime) || (option == .partial && full))
                        }
                    }
                    .accessibilityLabel(UI.outcome)
                    if outcome == .partial { actualInput }
                    if outcome == .completed {
                        Text(UI.complete)
                        Text(UI.future).font(.headline)
                        if future.isEmpty { Text(UI.none).foregroundStyle(Ink.secondary) }
                        ForEach(future) { part in
                            HStack {
                                Text(verbatim: Self.range(part)).monospacedDigit()
                                if part.schedulePinned == true { Text(UI.pin).foregroundStyle(Ink.accent) }
                            }
                        }
                    } else if outcome != nil {
                        Text(UI.preserve).font(.callout).foregroundStyle(Ink.secondary)
                        preview
                    } else {
                        Text(full ? UI.fullyRecorded : UI.choose).foregroundStyle(Ink.secondary)
                    }
                }
                .padding(.vertical, MistLayout.gap)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !current { Text(UI.changed).foregroundStyle(PlanCalendarLayout.amber) }
            else if let issue { Text(issue).font(.callout).foregroundStyle(.red) }
            Divider()
            HStack {
                Button(UI.cancel, action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button(outcome == .completed ? UI.done : UI.confirm) { commit() }
                    .mistPrimaryAction().disabled(!current || outcome == nil)
            }
        }
        .padding(PlannerLayout.margin)
        .onChange(of: draft) { _, _ in issue = nil }
        .onChange(of: addTime) { _, _ in issue = nil }
        .onChange(of: startSecond) { _, _ in issue = nil }
        .onChange(of: endSecond) { _, _ in issue = nil }
    }

    @ViewBuilder private var actualInput: some View {
        if request.existingSeconds > .zero {
            Toggle(UI.extra, isOn: $addTime).toggleStyle(.checkbox)
        }
        if request.existingSeconds == .zero || addTime {
            if request.part.minutes == PlanSchedulePart.minutesRange.lowerBound {
                HStack {
                    Stepper(UI.seconds(WorkLogUI.start, value: startSecond), value: $startSecond, in: UI.seconds)
                    Stepper(UI.seconds(WorkLogUI.end, value: endSecond), value: $endSecond, in: UI.seconds)
                }
            } else {
                let bounds = request.interval.start...request.interval.end
                HStack {
                    DatePicker(WorkLogUI.start, selection: $draft.start, in: bounds, displayedComponents: [.date, .hourAndMinute])
                    DatePicker(WorkLogUI.end, selection: $draft.end, in: bounds, displayedComponents: [.date, .hourAndMinute])
                }
            }
        } else {
            Text(UI.recorded).foregroundStyle(Ink.secondary)
        }
    }

    @ViewBuilder private var preview: some View {
        if let choice = try? disposition(),
           let updated = try? request.applying(choice, now: request.reference),
           let work = try? PlanRemainder(item: updated, now: request.reference) {
            PlanRemainderSummary(remainder: work)
        }
    }

    private func disposition() throws -> MissedPartReview.Choice {
        switch outcome {
        case .skipped: return .skipped
        case .partial:
            if request.existingSeconds > .zero, !addTime { return .partial(nil) }
            if request.part.minutes == PlanSchedulePart.minutesRange.lowerBound {
                guard UI.seconds.contains(startSecond), UI.seconds.contains(endSecond),
                      startSecond < endSecond else { throw WorkLogUI.invalid }
                let start = request.interval.start
                return .partial(.init(start: start.addingTimeInterval(TimeInterval(startSecond)),
                                      end: start.addingTimeInterval(TimeInterval(endSecond))))
            }
            let session = try draft.session(now: request.reference)
            guard let span = session.spans.first else { throw WorkLogUI.invalid }
            return .partial(span)
        case .completed: return .completed
        case nil: return .later
        }
    }

    private func commit() {
        do { try submit(disposition()) }
        catch { issue = error.localizedDescription }
    }
}
