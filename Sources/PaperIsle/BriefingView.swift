import SwiftUI
import Combine
import IsleCore
import OSLog

enum BriefingUI {
    static let title = "会前简报", icon = "list.clipboard"
    static let help = "按客户和项目生成本机会前简报，核对任务和资料来源"
    static let privacy = "默认读取本机计划和同步副本。从会议进入时核对当前场次。纪要与资料按选择读取，含附件文字合计上限为 \(MeetingBriefSourceBudget.batch / Policy.mebibyte) MiB。起始日只限定成果，待办和风险按生成时的状态统计。"
    static let customer = "客户文件夹", since = "成果起始日"
    static let includeNotes = "查找关联的历史纪要，生成后选择一篇核对结论"
    static let includeMaterials = "核对关联资料与上次核对记录的差异"
    static let generating = "正在核对所选来源…", generate = "生成简报", regenerate = "重新生成"
    static let unavailable = "无法读取客户目录。请核对 OmniFocus 扩展授权、本机同步副本和工作范围。"
    static let failed = "无法完整核对所选来源。请检查授权、同步副本和知识库状态，或缩小范围后重试。"
    static let stale = "范围、授权、时间或来源已变化，简报已清空。请重新核对。"
    static let refresh = "重新核对目录"
    static let inspect = "核对来源"
    static let width: CGFloat = 640, height: CGFloat = 570

    static func meeting(_ meeting: Meeting) -> String {
        ["核对场次", MeetingUI.time(meeting), meeting.title].joined(separator: PlanReport.Format.separator)
    }

    // An activation event can supersede a day change in the debounced calendar
    // feed. A customer-only report needs exactly the two clock notifications.
    static func changes(forMeeting: Bool, center: NotificationCenter = .default) -> AnyPublisher<Notification, Never> {
        if forMeeting { return CalendarBusyFeed.changes }
        return center.publisher(for: .NSCalendarDayChanged)
            .merge(with: center.publisher(for: .NSSystemTimeZoneDidChange))
            .eraseToAnyPublisher()
    }
}

struct CustomerBriefingButton: View {
    typealias UI = BriefingUI
    @ObservedObject var model: Workspace
    let meeting: Meeting?
    let request: MeetingRequest?
    let customer: OmniCustomerScope?
    @UIState private var showing = false

    init(model: Workspace, meeting: Meeting? = nil, request: MeetingRequest? = nil,
         customer: OmniCustomerScope? = nil) {
        self.model = model
        self.meeting = meeting
        self.request = request
        self.customer = customer
    }

    var body: some View {
        Button { showing = true } label: { Label(UI.title, systemImage: UI.icon) }
            .help(UI.help)
            .accessibilityLabel(UI.title)
            .accessibilityHint(UI.help)
            .sheet(isPresented: $showing) {
                BriefingView(model: model, meeting: meeting, request: request, customer: customer)
                    .labelStyle(.titleAndIcon)
            }
    }
}

private struct BriefingView: View {
    typealias UI = BriefingUI
    typealias Directory = BriefingViewDirectory
    @ObservedObject var model: Workspace
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @ObservedObject private var transfer: TaskTransfer
    @Environment(\.dismiss) private var dismiss
    let meeting: Meeting?
    let request: MeetingRequest?
    @UIState private var state: BriefingViewState<BriefingSession>
    @UIState private var revision = UUID()
    @UIState private var directory: Directory?
    @UIState private var issue: String?

    init(model: Workspace, meeting: Meeting?, request: MeetingRequest?, customer: OmniCustomerScope?) {
        self.model = model
        self.meeting = meeting
        self.request = request
        plans = model.plans
        links = model.taskLinks
        sync = model.omniRefresh
        writes = model.omniWrites
        transfer = model.taskTransfer
        let filter = BriefingViewInput(customer: customer, since: BriefingViewInput.initialDate(),
                                       includeMeeting: meeting != nil)
        _state = State(initialValue: BriefingViewState(input: filter))
    }

    private var lookup: Directory.Request {
        Directory.Request(revision: revision, folder: state.input.customer?.folderID)
    }

    private var calendarValid: Bool {
        if meeting == nil && request == nil { return true }
        guard let request, let meeting else { return false }
        do {
            try request.check()
            _ = try request.validated([meeting])
            return true
        } catch { return false }
    }

    private var current: Bool {
        calendarValid && directory?.current(model) != false && state.result?.current(model) != false
    }

    var body: some View {
        let valid = current
        let visible = valid && directory?.request == lookup ? directory : nil
        VStack(alignment: .leading, spacing: MeetingUI.gap) {
            Label(UI.title, systemImage: UI.icon).font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: MeetingUI.gap) {
                    Text(UI.privacy).font(.callout).foregroundStyle(.secondary)
                    if let visible {
                        BriefingViewFilters(directory: visible, input: $state.input, meeting: meeting)
                            .id(visible.id)
                        if let page = state.result {
                            BriefingViewResult(model: model, page: page,
                                               occurrence: state.input.includeMeeting ? meeting?.id : nil) {
                                if state.result?.id == page.id { invalidate() }
                            }.id(page.id)
                        }
                    } else if valid && issue == nil {
                        ProgressView(CustomerUI.loading)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !calendarValid { Text(MeetingPolicy.unavailable.message).foregroundStyle(.red) }
            else if let issue { Text(verbatim: issue).foregroundStyle(.red) }
            Divider()
            actions(visible)
        }
        .padding(MeetingUI.inset)
        .frame(minWidth: MeetingUI.minimumWidth, idealWidth: UI.width,
               minHeight: MeetingUI.minimumHeight, idealHeight: UI.height)
        .mistSheet()
        .task(id: lookup) { [lookup] in await load(lookup) }
        .task(id: state.ticket) { [id = state.ticket] in if let id { await generate(id) } }
        .task(id: state.result?.id ?? directory?.id) { await monitor() }
        .onChange(of: valid) { _, valid in if !valid { invalidate() } }
        .onChange(of: state.input) { _, _ in if directory != nil { issue = nil } }
        .onReceive(UI.changes(forMeeting: meeting != nil).receive(on: RunLoop.main)) { _ in invalidate() }
        .onDisappear { state.invalidate(); directory = nil }
    }

    private func actions(_ visible: Directory?) -> some View {
        HStack {
            if state.ticket != nil { ProgressView(UI.generating).controlSize(.small) }
            Spacer(minLength: .zero)
            Button(MeetingUI.close) { state.invalidate(); dismiss() }.keyboardShortcut(.cancelAction)
            if let visible {
                Button(state.result == nil ? UI.generate : UI.regenerate) {
                    issue = nil
                    state.start()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.ticket != nil || !visible.allows(state.input.customer))
            } else if issue != nil && calendarValid {
                Button(UI.refresh) { issue = nil; revision = UUID() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func invalidate() {
        state.invalidate()
        directory = nil
        issue = UI.stale
        MeetingPolicy.log.debug("Retired customer briefing")
    }

    private func load(_ key: Directory.Request) async {
        guard calendarValid else { invalidate(); return }
        do {
            let value = try await Directory.load(model, request: key, previous: directory)
            guard !Task.isCancelled, key == lookup, calendarValid else { return }
            directory = value
            issue = nil
        } catch {
            guard !Task.isCancelled, key == lookup else { return }
            state.invalidate()
            directory = nil
            issue = UI.unavailable
            MeetingPolicy.log.warning("Could not verify briefing directory")
        }
    }

    private func generate(_ id: UUID) async {
        guard state.ticket == id, !Task.isCancelled else { return }
        do {
            let input = state.input, now = Date.now
            let customer = try input.validate(meeting: meeting, request: request, now: now)
            guard current, directory?.request == lookup, directory?.allows(customer) == true else {
                throw OmniFolderIndex.unavailable
            }
            let page = try await BriefingSession.load(model, customer: customer, since: input.since,
                includeMaterials: input.includeMaterials, includeNotes: input.includeNotes,
                meeting: input.includeMeeting ? meeting : nil, request: input.includeMeeting ? request : nil, now: now)
            guard !Task.isCancelled, state.ticket == id else { return }
            guard current, page.current(model) else { invalidate(); return }
            state.accept(page, ticket: id)
        } catch {
            guard !Task.isCancelled, state.ticket == id else { return }
            state.invalidate()
            issue = UI.failed
            MeetingPolicy.log.warning("Could not verify customer briefing")
        }
    }

    private func monitor() async {
        guard let directory else { return }
        let page = state.result
        do {
            if let page { try await page.monitor(model) }
            else { try await directory.monitor(model) }
        } catch {
            guard !Task.isCancelled, directory.id == self.directory?.id, page?.id == state.result?.id else { return }
            invalidate()
        }
    }
}
