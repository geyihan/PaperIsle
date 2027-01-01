import SwiftUI
import IsleCore

enum WorkDayUI {
    static let dialog = "work-day-report", entry = "工作日报…", title = "工作日报"
    static let entryHelp = "按实际完成时间生成日报，沿用当前文件夹、项目、标签和搜索条件。可选择历史日期。"
    static let date = "日报日期", prior = "前一天", next = "后一天", today = "今天"
    static let back = "chevron.left", forward = "chevron.right"
    static let display = "显示", group = "按项目分组", time = "完成时间", extra = "临时工作标记"
    static let optional = "附加内容", notes = "本机任务备注", links = "关联文档链接"
    static let linkHint = "附上已完成任务所关联的文档标题和纸屿链接。未挂载或已移除的文档会跳过。"
    static let notesHint = "仅附上已完成任务的本机备注，可能包含私人内容。"
    static let pending = "当日待办与逾期"
    static let pendingHint = "按当前未完成状态重算。今天按打开日报的时刻判断逾期，历史日期按当天结束时判断。"
    static let repeated = "已列在当日待办或逾期中，下一工作日计划不再重复。"
    static let upcoming = "下一工作日计划", adjust = "调整…", done = "完成", supplement = "补充待办"
    static let scheduleHint = "按本机排期列出下一工作日的待办，跳过周六、周日。调整只影响本次日报。"
    static let noTasks = "当前范围内没有待办，可在下方补充。"
    static let summary = "工作总结", placeholder = "补充处理结果或遗留问题…"
    static let polish = "仅润色工作总结…", compose = "从已完成明细起草…"
    static let writingHint = "可仅润色手写总结，或使用已完成任务的数量、标题和可见标记起草总结。"
    static let writingConsent = "已核对本机和 Markdown 任务，允许输出和使用写作工具"
    static let writingConsentHint = "全部来源可能含私人任务。勾选后才可使用写作工具、复制、另存或转为笔记。内容改动后需重新核对。"
    static let nextPlaceholder = "每行一项，不写入计划…"
    static let localOnly = "基于本机副本，按实际完成时间统计。转为笔记并保存后可长期保留。"
    static let privateHint = "包含可选的工作资料，分享前请核对预览。"
    static let hiddenEdits = "有未附上的待办调整。勾选下一工作日计划可一并保留。"
    static let discard = "放弃这份日报的修改？", discardAction = "放弃修改", keep = "继续编辑"
    static let discardHint = "未另存的工作总结和待办调整会丢失。原任务、排期和已保存的笔记不会改变。"
    static let noResults = "没有实际完成的任务", emptyHint = "可填写工作总结生成记录，或切换日期和筛选范围。"
    static let hiddenTitle = "待办调整未附上"
    static let continueToNote = "仅转入预览内容"
    static let hiddenDetail = "未附上的待办调整不会进入笔记。返回勾选「下一工作日计划」可一并保留。"
    static let stale = "日报已过期"
    static let staleHint = "请关闭日报，重新载入本机计划后生成。"
    static let rescueHint = "下方的手写内容仍可选中复制。关闭后不会自动恢复。"
    static let stay = "返回查看"
    static let referenceIcon = "doc.text"
    static let icon = "calendar.badge.checkmark", invalidText = "未接受这次输入"
    static let size = CGSize(width: 804, height: 496)
    static let inset: CGFloat = 16, column: CGFloat = 216, space: CGFloat = 10, small: CGFloat = 6
    static let summaryHeight: CGFloat = 90
    static let popoverWidth: CGFloat = 356, popoverHeight: CGFloat = 312, noteHeight: CGFloat = 72
    static let syncedFormat = Desktop.dateFormat.year().hour().minute()
    static func synced(_ date: Date) -> String { "上次同步 " + date.formatted(syncedFormat) }
    static func count(_ text: String, limit: Int) -> String { "\(text.count)/\(limit)" }
    static func hint(_ draft: WorkDayDraft) -> String {
        let options = draft.options
        if draft.edits != draft.exportedEdits { return hiddenEdits }
        let sensitive = options.includeNotes || options.includeLinks || options.includePending || options.includeUpcoming
        return sensitive ? privateHint : localOnly
    }
}

/// An outdated preview must never be exported. Preserve the user's own
/// words for recovery, without displaying any task or document information.
struct WorkDayRecovery: View {
    private typealias UI = WorkDayUI
    let draft: WorkDayDraft

    var body: some View {
        let hasSummary = !draft.derivedSummary && !draft.summary.clean.isEmpty
        let hasPlan = !draft.options.upcomingNote.clean.isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: UI.inset) {
                Text(UI.stale).font(.title2.weight(.semibold))
                Text(UI.staleHint).foregroundStyle(Ink.secondary)
                if hasSummary || hasPlan {
                    Text(UI.rescueHint).foregroundStyle(Ink.secondary)
                    Divider()
                }
                if hasSummary {
                    Text(UI.summary).font(.headline)
                    Text(verbatim: draft.summary).textSelection(.enabled)
                }
                if hasPlan {
                    DisclosureGroup(UI.supplement) {
                        Text(verbatim: draft.options.upcomingNote).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, UI.small)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(UI.inset)
        }
    }
}

struct WorkDayNavigation: View {
    private typealias UI = WorkDayUI
    let date: Date
    let opened: Date
    let select: (Date) -> Void

    var body: some View {
        let today = PlanPolicy.calendar.startOfDay(for: opened)
        let previous = WorkDay.previousOrNext(date, by: WeekPolicy.prior, now: opened)
        let next = WorkDay.previousOrNext(date, by: WeekPolicy.next, now: opened)
        HStack(spacing: UI.small) {
            IconButton(UI.back, UI.prior) { if let previous { select(previous) } }.disabled(previous == nil)
            DatePicker(UI.date, selection: Binding(get: { date }, set: { select($0) }),
                       in: PlanPolicy.earliest...opened, displayedComponents: .date)
                .labelsHidden().fixedSize()
            IconButton(UI.forward, UI.next) { if let next { select(next) } }.disabled(next == nil)
            Button(UI.today) { select(today) }.fixedSize().disabled(today == date)
        }.fixedSize(horizontal: true, vertical: false)
    }
}

struct WorkDayControls: View {
    private typealias UI = WorkDayUI
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    @Binding var draft: WorkDayDraft
    let day: WorkDay?
    let linkIssue: String?
    let canWrite: Bool
    let write: (WorkDayWriting.Mode) -> Void
    @UIState private var adjusting = false

    var body: some View {
        // Keep the editor usable when the footer wraps or text grows. The
        // preview and its output controls stay in place while options scroll.
        GeometryReader { bounds in
            ScrollView {
                controls.frame(minHeight: bounds.size.height, alignment: .topLeading)
            }
        }
        .frame(width: UI.column).background(Ink.chrome)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: UI.small) {
            Text(UI.display).font(.headline)
            Toggle(UI.group, isOn: $draft.options.groupByProject)
            Toggle(UI.time, isOn: $draft.options.showTime)
            Toggle(UI.extra, isOn: $draft.options.showExtra)
            Divider()
            Text(UI.optional).font(.headline)
            Toggle(UI.notes, isOn: $draft.options.includeNotes).help(UI.notesHint)
            Toggle(UI.links, isOn: $draft.options.includeLinks)
                .disabled(linkIssue != nil && !draft.options.includeLinks).help(linkIssue ?? UI.linkHint)
            if day?.filter.folderID != nil {
                Toggle(UI.pending, isOn: $draft.options.includePending).help(UI.pendingHint)
            }
            HStack(spacing: UI.small) {
                Toggle(UI.upcoming, isOn: $draft.options.includeUpcoming).help(UI.scheduleHint)
                Spacer(minLength: .zero)
                if draft.options.includeUpcoming, let day {
                    Button(UI.adjust) { adjusting = true }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                        .popover(isPresented: $adjusting) {
                            WorkDayAdjustments(day: day, options: $draft.options)
                        }
                }
            }
            Divider()
            WorkDayText(title: UI.summary, placeholder: UI.placeholder, text: $draft.summary,
                        validate: WorkDayReport.validateSummary,
                        writing: appleWritingEnabled ? WorkDayWritingMenu(
                            enabled: canWrite, hasSummary: !draft.summary.clean.isEmpty,
                            hasDetails: day?.completed.isEmpty == false, write: write
                        ) : nil)
                .frame(minHeight: UI.summaryHeight)
        }
        .toggleStyle(.checkbox)
        .padding(UI.inset).frame(width: UI.column)
    }
}

struct WorkDayWritingMenu: View {
    let enabled: Bool
    let hasSummary: Bool
    let hasDetails: Bool
    let write: (WorkDayWriting.Mode) -> Void

    var body: some View {
        Menu {
            Button(WorkDayUI.polish) { write(.summary) }.disabled(!hasSummary)
            Button(WorkDayUI.compose) { write(.details) }.disabled(!hasDetails)
        } label: {
            Label(AppleWritingUI.title, systemImage: AppleWritingUI.symbol).labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(Ink.accent).accessibilityLabel(AppleWritingUI.title)
        .help(WorkDayUI.writingHint).disabled(!enabled || (!hasSummary && !hasDetails))
    }
}

private struct WorkDayAdjustments: View {
    private typealias UI = WorkDayUI
    let day: WorkDay
    @Binding var options: WorkDayOptions
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: UI.space) {
            HStack {
                Text(UI.upcoming + PlanReport.Format.separator + PlanReport.Format.date(day.nextDate)).font(.headline)
                Spacer()
                Button(UI.done) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(UI.scheduleHint).font(.callout).foregroundStyle(Ink.secondary)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: UI.space) {
                    if day.upcoming.isEmpty { Text(UI.noTasks).foregroundStyle(Ink.secondary) }
                    ForEach(day.upcoming) { item in
                        let name = item.project?.fullName ?? OmniSyncUI.inbox
                        let project = day.filter.sources == .all ? item.origin.label + PlanReport.Format.separator + name : name
                        let repeated = options.includePending && day.overlappingUpcoming.contains(item.id)
                        Toggle(isOn: repeated ? .constant(false) : selected(item.id)) {
                            VStack(alignment: .leading, spacing: MistLayout.compact) {
                                Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                                Text(verbatim: project).font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                            }
                        }.toggleStyle(.checkbox).disabled(repeated)
                            .help(repeated ? UI.repeated : item.title + PlanReport.Format.separator + project)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            WorkDayText(title: UI.supplement, placeholder: UI.nextPlaceholder, text: $options.upcomingNote,
                        validate: WorkDayReport.validateUpcomingNote)
                .frame(height: UI.noteHeight)
        }
        .padding(UI.inset).frame(width: UI.popoverWidth, height: UI.popoverHeight)
        .background(Ink.sheet).foregroundStyle(Ink.primary)
    }

    private func selected(_ id: UUID) -> Binding<Bool> {
        Binding(get: { !options.excludedUpcoming.contains(id) }, set: { included in
            if included { options.excludedUpcoming.remove(id) }
            else { options.excludedUpcoming.insert(id) }
        })
    }
}

struct WorkDayText: View {
    private typealias UI = WorkDayUI
    let title: String
    let placeholder: String
    @Binding var text: String
    let validate: (String) throws -> Void
    var limit = WorkDayReport.summaryLimit
    var writing: WorkDayWritingMenu?
    @UIState private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: UI.small) {
            HStack(spacing: UI.small) {
                Text(title).font(.headline)
                writing
                Spacer(minLength: .zero)
                Text(UI.count(text, limit: limit)).font(.caption).monospacedDigit().foregroundStyle(Ink.secondary)
            }
            TextEditor(text: Binding(get: { text }, set: { value in
                do { try validate(value); text = value }
                catch { problem = error.localizedDescription }
            }))
            .font(.body).scrollContentBackground(.hidden).accessibilityLabel(title)
            .padding(UI.small).frame(maxHeight: .infinity)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).stroke(Ink.edge) }
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).foregroundStyle(Ink.secondary).font(.callout)
                        .padding(UI.space).allowsHitTesting(false)
                }
            }
        }
        .alert(UI.invalidText, isPresented: Binding(get: { problem != nil },
                            set: { if !$0 { problem = nil } })) {
            Button(UI.done) { problem = nil }
        } message: { Text(problem ?? "") }
    }
}
