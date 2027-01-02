import Foundation
import IsleCore
import SwiftUI

private enum PeriodCopy {
    static let width: CGFloat = 560, height: CGFloat = 620, noteHeight: CGFloat = 88
    static let buttonTitle = "周期与复盘", periodSection = "项目周期"
    static let summarySection = "周期摘要", noteSection = "复盘记录"
    static let projectLabel = "项目", statusLabel = "状态", previewTag = "预览（尚未保存）"
    static let startLabel = "开始日期", endLabel = "结束日期"
    static let timeProgress = "时间进度", taskProgress = "任务进度"
    static let weekLabel = "当前周次", taskCountLabel = "任务完成"
    static let periodWorkLabel = "周期完成与投入", weekWorkLabel = "本周完成与投入"
    static let projectedLabel = "预计完成", documentsLabel = "关联文档", missing = "—"
    static let ruleNote = "本周按起点每 7 天划分，父子任务均计入统计，时间进度按已过去天数计算。"
    static let notePlaceholder = "记录成果、阻碍与下一步（首次保存可留空）"
    static let emptyHistory = "暂无历史记录", emptyNote = "未填写复盘", notStarted = "未开始"
    static let reload = "重新载入", close = "关闭", save = "保存", saved = "已保存周期与复盘"
    static let stale = "数据状态已变化，请关闭后重新打开。"
    static let notLoaded = "尚未读取到存档，请先重新载入。"
    static let zoneChanged = "时区已变化，请重新载入后再保存。"
    static let rangeTooLong = "周期跨度不能超过 \(ProjectPeriodArchive.maxDays) 天。"
    static let noteTooLong = "复盘记录不能超过 \(ProjectPeriodArchive.maxNote) 字。"
    static let invalidProject = "当前项目标识无效。", invalidRange = "结束日期不能早于开始日期。"
    static let discardTitle = "放弃未保存的修改？", discardAction = "放弃并关闭", continueEditing = "继续编辑"
    static func historyTitle(_ count: Int) -> String { "历史记录（\(count)）" }
    static func ended(_ weeks: Int) -> String { "已结束（共 \(weeks) 周）" }
    static func week(_ index: Int, of count: Int) -> String { "第 \(index)/\(count) 周" }
    static func taskCount(_ finished: Int, _ total: Int, _ remaining: Int) -> String { "\(finished)/\(total)（剩余 \(remaining)）" }
    static func work(_ completed: Int, _ seconds: Int) -> String { "\(completed) 项 · \(PlanWorkFormat.duration(seconds))" }
    static func noteCount(_ count: Int) -> String { "\(count)/\(ProjectPeriodArchive.maxNote)" }
}

enum ProjectPeriodLogic {
    struct PeriodRange: Equatable, Sendable { let start: Date; let end: Date }

    static func calendar(for zone: TimeZone) -> Calendar {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        return calendar
    }

    static func normalizedRange(start: Date, end: Date, calendar: Calendar) -> PeriodRange {
        PeriodRange(start: calendar.startOfDay(for: start), end: calendar.startOfDay(for: end))
    }

    static func defaultRange(now: Date, calendar: Calendar) -> PeriodRange {
        let start = calendar.startOfDay(for: now)
        guard let month = calendar.dateInterval(of: .month, for: start),
              let last = calendar.date(byAdding: .day, value: -1, to: month.end) else {
            return PeriodRange(start: start, end: start)
        }
        return PeriodRange(start: start, end: calendar.startOfDay(for: last))
    }

    static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func normalizedNote(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static let maxDays = ProjectPeriodArchive.maxDays
    static let maxNote = ProjectPeriodArchive.maxNote

    static func isDateDirty(current: PeriodRange, baseline: PeriodRange?, defaultRange: PeriodRange) -> Bool {
        current != (baseline ?? defaultRange)
    }

    static func isDirty(current: PeriodRange, baseline: PeriodRange?, defaultRange: PeriodRange, note: String) -> Bool {
        normalizedNote(note) != nil || isDateDirty(current: current, baseline: baseline, defaultRange: defaultRange)
    }

    static func dayCount(from start: Date, to end: Date, calendar: Calendar) -> Int? {
        let startDay = calendar.startOfDay(for: start)
        let endDay = calendar.startOfDay(for: end)
        guard startDay <= endDay,
              let diff = calendar.dateComponents([.day], from: startDay, to: endDay).day else {
            return nil
        }
        return diff + 1
    }

    static func preserveCalendarDay(_ date: Date, from source: Calendar, to target: Calendar) -> Date {
        let components = source.dateComponents([.year, .month, .day], from: date)
        if let mapped = target.date(from: components) {
            return target.startOfDay(for: mapped)
        }
        return target.startOfDay(for: date)
    }

    static func preserveCalendarRange(_ range: PeriodRange, from source: Calendar, to target: Calendar) -> PeriodRange {
        PeriodRange(
            start: preserveCalendarDay(range.start, from: source, to: target),
            end: preserveCalendarDay(range.end, from: source, to: target)
        )
    }

    static func reloadedRange(
        current: PeriodRange,
        baseline: PeriodRange?,
        defaultRange: PeriodRange,
        latest: PeriodRange?,
        newDefault: PeriodRange,
        from sourceCalendar: Calendar,
        to targetCalendar: Calendar
    ) -> PeriodRange {
        let normalizedCurrent = normalizedRange(start: current.start, end: current.end, calendar: sourceCalendar)
        if isDateDirty(current: normalizedCurrent, baseline: baseline, defaultRange: defaultRange) {
            return preserveCalendarRange(normalizedCurrent, from: sourceCalendar, to: targetCalendar)
        }
        return latest ?? newDefault
    }

    static func canOpen(projectID: String, version: UUID, generation: UUID, issue: String?) -> Bool {
        !isBlank(projectID) && version == generation && issue == nil
    }

    static func isStale(home: URL, currentHome: URL, version: UUID, generation: UUID, issue: String?) -> Bool {
        home != currentHome || version != generation || issue != nil
    }

    static func canSave(
        projectID: String, current: PeriodRange, baseline: PeriodRange?, defaultRange: PeriodRange,
        note: String, hasSnapshot: Bool, isLoading: Bool, isSaving: Bool, isStale: Bool, isZoneCurrent: Bool,
        calendar: Calendar = PlanPolicy.calendar
    ) -> Bool {
        guard hasSnapshot, !isLoading, !isSaving, !isStale, isZoneCurrent, !isBlank(projectID) else { return false }
        guard let days = dayCount(from: current.start, to: current.end, calendar: calendar),
              days <= maxDays else { return false }
        guard note.count <= maxNote else { return false }
        return baseline == nil || isDirty(current: current, baseline: baseline, defaultRange: defaultRange, note: note)
    }

    static func clampFraction(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }

    static func percent(_ value: Double) -> String {
        "\(Int((clampFraction(value) * 100).rounded()))%"
    }

    static func weekStatus(_ summary: ProjectPeriodSummary, now: Date, end: Date, calendar: Calendar) -> String {
        if summary.weekIndex <= 0 { return PeriodCopy.notStarted }
        if calendar.startOfDay(for: now) > calendar.startOfDay(for: end) { return PeriodCopy.ended(summary.weekCount) }
        return PeriodCopy.week(summary.weekIndex, of: summary.weekCount)
    }

    static func format(_ date: Date, zone: TimeZone, includeTime: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = zone
        formatter.dateStyle = .medium
        formatter.timeStyle = includeTime ? .short : .none
        return formatter.string(from: date)
    }
}

struct ProjectPeriodButton: View {
    private struct SheetContext: Identifiable {
        let id = UUID()
        let home: URL, projectID: String, title: String, items: [PlanItem], version: UUID, allowHistory: Bool
    }

    @ObservedObject var store: PlanStore
    let projectID: String, title: String, items: [PlanItem], version: UUID, allowHistory: Bool
    @UIState private var context: SheetContext?

    init(store: PlanStore, projectID: String, title: String, items: [PlanItem], version: UUID, allowHistory: Bool) {
        self.store = store
        self.projectID = projectID
        self.title = title
        self.items = items
        self.version = version
        self.allowHistory = allowHistory
    }

    private var canOpen: Bool {
        ProjectPeriodLogic.canOpen(projectID: projectID, version: version, generation: store.generation, issue: store.issue)
    }

    var body: some View {
        Button(PeriodCopy.buttonTitle) {
            guard canOpen else { return }
            context = SheetContext(home: store.reportHome, projectID: projectID, title: title, items: items, version: version, allowHistory: allowHistory)
        }
        .disabled(!canOpen)
        .sheet(item: $context) { sheet in
            ProjectPeriodSheet(store: store, home: sheet.home, projectID: sheet.projectID, title: sheet.title, items: sheet.items, version: sheet.version, allowHistory: sheet.allowHistory)
        }
    }
}

private struct ProjectPeriodSheet: View {
    private struct SummaryKey: Equatable, Sendable {
        let range: ProjectPeriodLogic.PeriodRange, zone: TimeZone, reloadCount: Int, version: UUID, hasLoaded: Bool, loading: Bool
    }
    private struct SummaryOutput {
        let value: ProjectPeriodSummary, zone: TimeZone, now: Date, end: Date
    }

    @ObservedObject var store: PlanStore
    let home: URL, projectID: String, title: String, items: [PlanItem], version: UUID, allowHistory: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.timeZone) private var environmentTimeZone
    @UIState private var snapshot: ProjectPeriodArchive.Snapshot?
    @UIState private var history: [ProjectPeriodArchive.Record] = []
    @UIState private var baseline: ProjectPeriodLogic.PeriodRange?
    @UIState private var defaultRange: ProjectPeriodLogic.PeriodRange
    @UIState private var start: Date
    @UIState private var end: Date
    @UIState private var note = ""
    @UIState private var loadedZone: TimeZone?
    @UIState private var draftZone: TimeZone
    @UIState private var hasLoaded = false
    @UIState private var loading = false
    @UIState private var saving = false
    @UIState private var reloadCount = 0
    @UIState private var errorMessage: String?
    @UIState private var savedNotice: String?
    @UIState private var summaryError: String?
    @UIState private var summaryOutput: SummaryOutput?
    @UIState private var historyExpanded = false
    @UIState private var confirmClose = false

    init(store: PlanStore, home: URL, projectID: String, title: String, items: [PlanItem], version: UUID, allowHistory: Bool) {
        self.store = store
        self.home = home
        self.projectID = projectID
        self.title = title
        self.items = items
        self.version = version
        self.allowHistory = allowHistory
        let zone = TimeZone.current
        let defaults = ProjectPeriodLogic.defaultRange(now: Date(), calendar: ProjectPeriodLogic.calendar(for: zone))
        _defaultRange = UIState(initialValue: defaults)
        _start = UIState(initialValue: defaults.start)
        _end = UIState(initialValue: defaults.end)
        _draftZone = UIState(initialValue: zone)
    }

    private var activeZone: TimeZone { loadedZone ?? draftZone }
    private var activeCalendar: Calendar { ProjectPeriodLogic.calendar(for: activeZone) }
    private var currentRange: ProjectPeriodLogic.PeriodRange { ProjectPeriodLogic.normalizedRange(start: start, end: end, calendar: activeCalendar) }
    private var isStale: Bool { ProjectPeriodLogic.isStale(home: home, currentHome: store.reportHome, version: version, generation: store.generation, issue: store.issue) }
    private var isZoneChanged: Bool {
        let _ = environmentTimeZone
        return loadedZone != nil && loadedZone != .current
    }
    private var rangeDayCount: Int? { ProjectPeriodLogic.dayCount(from: currentRange.start, to: currentRange.end, calendar: activeCalendar) }
    private var isInvalidRange: Bool { rangeDayCount == nil }
    private var isRangeTooLong: Bool { (rangeDayCount ?? 0) > ProjectPeriodLogic.maxDays }
    private var isNoteTooLong: Bool { note.count > ProjectPeriodLogic.maxNote }
    private var isDirty: Bool { ProjectPeriodLogic.isDirty(current: currentRange, baseline: baseline, defaultRange: defaultRange, note: note) }
    private var canSave: Bool {
        let _ = environmentTimeZone
        return ProjectPeriodLogic.canSave(
            projectID: projectID, current: currentRange, baseline: baseline, defaultRange: defaultRange, note: note,
            hasSnapshot: snapshot != nil, isLoading: loading, isSaving: saving, isStale: isStale, isZoneCurrent: loadedZone == .current,
            calendar: activeCalendar
        )
    }
    private var summaryKey: SummaryKey {
        SummaryKey(range: currentRange, zone: activeZone, reloadCount: reloadCount, version: version, hasLoaded: hasLoaded, loading: loading)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                noticeSection
                periodSection
                summarySection
                noteSection
                historySection
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
        .frame(width: PeriodCopy.width, height: PeriodCopy.height)
        .background(Ink.sheet)
        .interactiveDismissDisabled(saving || isDirty)
        .task(id: reloadCount) { await load() }
        .task(id: summaryKey) { await refreshSummary(for: summaryKey) }
        .onChange(of: isDirty) { _, dirty in if dirty { savedNotice = nil } }
        .confirmationDialog(PeriodCopy.discardTitle, isPresented: $confirmClose, titleVisibility: .visible) {
            Button(PeriodCopy.discardAction, role: .destructive) { dismiss() }
            Button(PeriodCopy.continueEditing, role: .cancel) {}
        }
    }

    @ViewBuilder private var noticeSection: some View {
        if isStale || isZoneChanged || errorMessage != nil || savedNotice != nil {
            Section {
                if isStale { Text(PeriodCopy.stale).foregroundStyle(Ink.accent) }
                if isZoneChanged {
                    if errorMessage == nil {
                        LabeledContent {
                            Button(PeriodCopy.reload) { reloadCount += 1 }.disabled(saving || loading)
                        } label: { Text(PeriodCopy.zoneChanged).foregroundStyle(Ink.accent) }
                    } else {
                        Text(PeriodCopy.zoneChanged).foregroundStyle(Ink.accent)
                    }
                }
                if let errorMessage {
                    LabeledContent {
                        Button(PeriodCopy.reload) { reloadCount += 1 }.disabled(saving || loading)
                    } label: { Text(errorMessage).foregroundStyle(Ink.primary) }
                } else if let savedNotice {
                    Text(savedNotice).foregroundStyle(Ink.secondary)
                }
            }
        }
    }

    private var periodSection: some View {
        Section(PeriodCopy.periodSection) {
            LabeledContent(PeriodCopy.projectLabel, value: title)
            if hasLoaded && baseline == nil {
                LabeledContent(PeriodCopy.statusLabel) { Text(PeriodCopy.previewTag).foregroundStyle(Ink.accent) }
            }
            DatePicker(PeriodCopy.startLabel, selection: $start, in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: .date)
            DatePicker(PeriodCopy.endLabel, selection: $end, in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: .date)
            if isInvalidRange {
                Text(PeriodCopy.invalidRange).font(.caption).foregroundStyle(Ink.accent)
            } else if isRangeTooLong {
                Text(PeriodCopy.rangeTooLong).font(.caption).foregroundStyle(Ink.accent)
            }
            if allowHistory && !store.preferences.workScope.active {
                ProjectPeriodHistoryButton(home: home, projectID: projectID, items: items) { s, e in
                    guard !loading, !saving, !isStale else { return }
                    start = activeCalendar.startOfDay(for: s)
                    end = activeCalendar.startOfDay(for: e)
                }
                .disabled(loading || saving || isStale)
            }
        }
        .environment(\.timeZone, activeZone)
        .environment(\.calendar, activeCalendar)
        .disabled(loading || saving || isStale)
    }

    private var summarySection: some View {
        Section(PeriodCopy.summarySection) {
            if loading || (!hasLoaded && errorMessage == nil) {
                ProgressView().controlSize(.small)
            } else if !hasLoaded {
                Text(PeriodCopy.notLoaded).foregroundStyle(Ink.secondary)
            } else if let out = summaryOutput {
                let s = out.value, cal = ProjectPeriodLogic.calendar(for: out.zone)
                progressRow(PeriodCopy.timeProgress, s.timeFraction)
                progressRow(PeriodCopy.taskProgress, s.taskFraction)
                LabeledContent(PeriodCopy.weekLabel, value: ProjectPeriodLogic.weekStatus(s, now: out.now, end: out.end, calendar: cal))
                LabeledContent(PeriodCopy.taskCountLabel, value: PeriodCopy.taskCount(s.finished, s.total, s.remaining))
                LabeledContent(PeriodCopy.periodWorkLabel, value: PeriodCopy.work(s.periodCompleted, s.periodSeconds))
                LabeledContent(PeriodCopy.weekWorkLabel, value: weekWorkValue(s, zone: out.zone))
                LabeledContent(PeriodCopy.projectedLabel, value: s.projectedFinish.map { ProjectPeriodLogic.format($0, zone: out.zone) } ?? PeriodCopy.missing)
                LabeledContent(PeriodCopy.documentsLabel, value: "\(s.documentCount)")
                Text(PeriodCopy.ruleNote).font(.caption).foregroundStyle(Ink.secondary)
            } else if let summaryError {
                Text(summaryError).foregroundStyle(Ink.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func progressRow(_ label: String, _ fraction: Double) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            LabeledContent(label, value: ProjectPeriodLogic.percent(fraction))
            ProgressView(value: ProjectPeriodLogic.clampFraction(fraction)).tint(Ink.accent)
        }
    }

    private func weekWorkValue(_ s: ProjectPeriodSummary, zone: TimeZone) -> String {
        let base = PeriodCopy.work(s.weekCompleted, s.weekSeconds)
        guard s.weekIndex > 0 else { return base }
        return "\(base)（\(ProjectPeriodLogic.format(s.weekStart, zone: zone)) – \(ProjectPeriodLogic.format(s.weekEnd, zone: zone))）"
    }

    private var noteSection: some View {
        Section(PeriodCopy.noteSection) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $note).frame(minHeight: PeriodCopy.noteHeight).scrollContentBackground(.hidden).disabled(loading || saving || isStale)
                if note.isEmpty {
                    Text(PeriodCopy.notePlaceholder).foregroundStyle(Ink.secondary)
                        .padding(.top, MistLayout.interval).padding(.leading, MistLayout.interval).allowsHitTesting(false)
                }
            }
            HStack {
                Text(PeriodCopy.noteCount(note.count)).font(.caption).foregroundStyle(isNoteTooLong ? Ink.accent : Ink.secondary)
                if isNoteTooLong {
                    Text(PeriodCopy.noteTooLong).font(.caption).foregroundStyle(Ink.accent)
                }
            }
        }
    }

    private var historySection: some View {
        Section {
            DisclosureGroup(PeriodCopy.historyTitle(history.count), isExpanded: $historyExpanded) {
                if history.isEmpty {
                    Text(PeriodCopy.emptyHistory).foregroundStyle(Ink.secondary)
                } else {
                    ForEach(history) { record in
                        VStack(alignment: .leading, spacing: MistLayout.interval) {
                            LabeledContent(
                                "\(ProjectPeriodLogic.format(record.start, zone: activeZone)) – \(ProjectPeriodLogic.format(record.end, zone: activeZone))",
                                value: ProjectPeriodLogic.format(record.savedAt, zone: activeZone, includeTime: true)
                            )
                            Text(record.note.flatMap(ProjectPeriodLogic.normalizedNote) ?? PeriodCopy.emptyNote).foregroundStyle(Ink.secondary)
                        }
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: MistLayout.gap) {
            Button(PeriodCopy.reload) { reloadCount += 1 }.disabled(saving || loading)
            Spacer()
            Button(PeriodCopy.close) { if isDirty { confirmClose = true } else { dismiss() } }.disabled(saving)
            Button {
                guard canSave else { return }
                Task { await save() }
            } label: {
                if saving { ProgressView().controlSize(.small) } else { Text(PeriodCopy.save) }
            }
            .buttonStyle(.borderedProminent).tint(Ink.accent).disabled(!canSave)
        }
        .padding(MistLayout.gap)
    }

    @MainActor private func load() async {
        guard !saving else { return }
        let token = reloadCount
        loading = true
        defer {
            if token == reloadCount {
                loading = false
            }
        }
        errorMessage = nil
        savedNotice = nil
        snapshot = nil
        let targetHome = home, targetProjectID = projectID, zone = TimeZone.current
        let cal = ProjectPeriodLogic.calendar(for: zone), now = Date()
        do {
            let loaded = try await Task.detached {
                try Task.checkCancellation()
                return try ProjectPeriodArchive(home: targetHome).read()
            }.value
            guard !Task.isCancelled, token == reloadCount else { return }
            let records = loaded.records(for: targetProjectID)
            let latest = records.first.map { ProjectPeriodLogic.normalizedRange(start: $0.start, end: $0.end, calendar: cal) }
            let newDefaults = ProjectPeriodLogic.defaultRange(now: now, calendar: cal)
            let oldCal = ProjectPeriodLogic.calendar(for: draftZone)
            let resolved = ProjectPeriodLogic.reloadedRange(
                current: ProjectPeriodLogic.PeriodRange(start: start, end: end),
                baseline: baseline,
                defaultRange: defaultRange,
                latest: latest,
                newDefault: newDefaults,
                from: oldCal,
                to: cal
            )
            snapshot = loaded
            history = records
            loadedZone = zone
            draftZone = zone
            baseline = latest
            defaultRange = newDefaults
            start = resolved.start
            end = resolved.end
            hasLoaded = true
        } catch is CancellationError { return } catch {
            guard !Task.isCancelled, token == reloadCount else { return }
            errorMessage = error.localizedDescription
        }
    }

    @MainActor private func refreshSummary(for key: SummaryKey) async {
        guard key.hasLoaded, !key.loading else {
            summaryOutput = nil
            summaryError = nil
            return
        }
        let snapshotItems = items, cal = ProjectPeriodLogic.calendar(for: key.zone), now = Date()
        do {
            let value = try await Task.detached {
                try Task.checkCancellation()
                return try ProjectPeriodSummary(items: snapshotItems, start: key.range.start, end: key.range.end, now: now, calendar: cal)
            }.value
            guard !Task.isCancelled, key == summaryKey else { return }
            summaryOutput = SummaryOutput(value: value, zone: key.zone, now: now, end: key.range.end)
            summaryError = nil
        } catch is CancellationError { return } catch {
            guard !Task.isCancelled, key == summaryKey else { return }
            summaryOutput = nil; summaryError = error.localizedDescription
        }
    }

    @MainActor private func save() async {
        guard !saving, !loading else { return }
        saving = true
        defer { saving = false }
        errorMessage = nil
        savedNotice = nil
        guard !isStale else { errorMessage = PeriodCopy.stale; return }
        guard let snapshot, let loadedZone else { errorMessage = PeriodCopy.notLoaded; return }
        guard loadedZone == .current else { errorMessage = PeriodCopy.zoneChanged; return }
        guard !ProjectPeriodLogic.isBlank(projectID) else { errorMessage = PeriodCopy.invalidProject; return }
        let cal = ProjectPeriodLogic.calendar(for: loadedZone)
        let range = ProjectPeriodLogic.normalizedRange(start: start, end: end, calendar: cal)
        guard let days = ProjectPeriodLogic.dayCount(from: range.start, to: range.end, calendar: cal) else {
            errorMessage = PeriodCopy.invalidRange; return
        }
        guard days <= ProjectPeriodLogic.maxDays else { errorMessage = PeriodCopy.rangeTooLong; return }
        guard note.count <= ProjectPeriodLogic.maxNote else { errorMessage = PeriodCopy.noteTooLong; return }
        do {
            try store.checkRevision(version)
            let targetHome = home, targetProjectID = projectID, trimmedNote = ProjectPeriodLogic.normalizedNote(note)
            let updated = try await Task.detached {
                try Task.checkCancellation()
                return try ProjectPeriodArchive(home: targetHome).save(projectID: targetProjectID, start: range.start, end: range.end, note: trimmedNote, replacing: snapshot)
            }.value
            guard !Task.isCancelled else { return }
            self.snapshot = updated; self.history = updated.records(for: targetProjectID)
            self.baseline = range; self.start = range.start; self.end = range.end
            self.draftZone = loadedZone
            self.note = ""; self.hasLoaded = true; self.savedNotice = PeriodCopy.saved
        } catch is CancellationError { return } catch {
            savedNotice = nil; errorMessage = error.localizedDescription
        }
    }
}
