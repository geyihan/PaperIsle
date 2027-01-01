import SwiftUI
import IsleCore
import IsleStorage

@MainActor
struct MCPProposalPane: View {
    private enum UI {
        static let inbox = "审核提案", drafts = "本机提案草稿", empty = "暂无内容"
        static let hint = "以下内容由客户端提供。核准仅保存为本机草稿，不执行指令、不写入任务，也不向客户端返回处理结果。"
        static let local = "草稿保存在此 Mac，撤回授权后仍可编辑或删除。创建任务前须另行确认。"
        static let back = "返回", refresh = "刷新", save = "保存修改", accept = "核准并保存草稿"
        static let reject = "拒绝提案", remove = "删除草稿", cancel = "取消"
        static let confirm = "此操作无法撤销。", failed = "操作未完成，请刷新后核对提案和本机草稿。"
        static let invalid = "请输入有效的单行标题。"
        static let abandon = "放弃修改", unsaved = "修改尚未保存。返回会丢弃本次输入。"
        static let saveFirst = "请先保存标题，再创建本机任务。"
        static let create = "创建本机任务…", submit = "创建本机任务", finish = "移除已创建任务的草稿"
        static let created = "已在计划中心创建未归类的本机任务。", finished = "已核对已有任务并移除对应草稿。"
        static let destination = "任务将加入计划中心的未归类列表，来源将作为补充资料关联。不会写入 OmniFocus。已启用的日历同步仍会生效。"
        static let invalidate = "创建后会移除这份草稿，并使当前计划快照失效。请先处理其他待审的计划提案。"
        static let cleanup = "计划中心已有与这份草稿一致的本机任务。仅移除草稿，不重复创建或修改任务。"
        static let allDay = "该截止时间是本机零点，计划中心按当天全天处理。"
        static let sourceFailed = "无法核对来源，暂不能核准。请返回刷新，或拒绝此提案。"
        static let sources = "来源资料", separator = " · ", newline = "\n"
        static func project(_ name: String) -> String { "参考项目 · \(name)" }
        static func source(_ name: String, title: String) -> String { name + separator + title }
        static func planned(_ day: String, time: String?) -> String { "本机计划日 \(day)" + (time.map { " \($0)" } ?? "") }
        static func due(_ instant: String) -> String { "截止 \(instant)" }
        static func estimate(_ minutes: Int) -> String { "预计 \(minutes) 分钟" }
        static func sourceCount(_ count: Int) -> String { "来源 \(count) 篇" }
        static let spacing: CGFloat = 12
        static let lines = 2
    }

    private enum Prompt {
        case remove, abandon, create(MCPProposalTask)
    }

    private enum Row: Identifiable, Sendable {
        case pending(MCPAccess.PlanProposal)
        case draft(MCPProposalDrafts.Draft)

        var id: UUID {
            switch self {
            case .pending(let item): item.id
            case .draft(let item): item.id
            }
        }

        var title: String {
            switch self {
            case .pending(let item): item.title
            case .draft(let item): item.title
            }
        }

        var schedule: MCPAccess.PlanSchedule? {
            switch self {
            case .pending(let item): item.schedule
            case .draft(let item): item.schedule
            }
        }

        var sourceCount: Int {
            switch self {
            case .pending(let item): item.sources?.count ?? .zero
            case .draft(let item): item.citations?.count ?? .zero
            }
        }
    }

    var model: Workspace? = nil
    let home: URL
    let access: MCPPlanAuthorization?
    let close: () -> Void
    @UIState private var rows: [Row] = []
    @UIState private var selected: Row?
    @UIState private var title = ""
    @UIState private var issue: String?
    @UIState private var notice: String?
    @UIState private var prompt: Prompt?
    @UIState private var citations = [MCPAccess.ProposalCitation]()
    @UIState private var busy = false

    private var discard: String { access == nil ? UI.remove : UI.reject }
    private var changed: Bool { selected.map { !$0.title.utf8.elementsEqual(title.utf8) } ?? false }
    private var protect: Bool { busy || changed }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.spacing) {
            HStack {
                Text(access == nil ? UI.drafts : UI.inbox).font(.title2.bold())
                if let access { Text(verbatim: access.client.name).lineLimit(1) }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            Text(access == nil ? UI.local : UI.hint).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                if let selected {
                    VStack(alignment: .leading, spacing: UI.spacing) {
                        label(selected, expanded: true)
                        TextField(MCPProposalDrafts.Rule.field, text: $title)
                        if !valid { Text(UI.invalid).foregroundStyle(.red) }
                        else if access == nil && changed { Text(UI.saveFirst).foregroundStyle(.secondary) }
                        if !citations.isEmpty { sourceList }
                    }.padding(UI.spacing)
                } else if rows.isEmpty && !busy && issue == nil {
                    Text(UI.empty).foregroundStyle(.secondary).padding()
                } else {
                    LazyVStack(alignment: .leading, spacing: UI.spacing) {
                        ForEach(rows) { row in
                            Button { choose(row) } label: { label(row, expanded: false) }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }.padding(UI.spacing)
                }
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Button(UI.back) {
                    if selected == nil { close() }
                    else if changed { prompt = .abandon }
                    else { returnToList() }
                }.keyboardShortcut(.cancelAction)
                Spacer()
                if let selected {
                    Button(discard, role: .destructive) { prompt = .remove }
                    Button(access == nil ? UI.save : UI.accept) { run(selected, saving: true) }
                        .disabled(!valid || citations.count != selected.sourceCount || (access == nil && !changed))
                    if case .draft(let draft) = selected, let model {
                        Button(UI.create) { prepare(draft, in: model) }
                            .disabled(changed || !valid)
                    }
                } else {
                    Button(UI.refresh) { run() }
                }
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(protect)
        .onAppear { if selected == nil { run() } }
        .onChange(of: protect, initial: true) { _, value in model?.mcpReviewPending = value }
        .onDisappear { model?.mcpReviewPending = false }
        .confirmationDialog(promptTitle(prompt), isPresented: Binding(
            get: { prompt != nil }, set: { if !$0 { prompt = nil } }
        ), titleVisibility: .visible, presenting: prompt) { action in
            switch action {
            case .remove:
                Button(discard, role: .destructive) { if let selected { run(selected) } }
            case .abandon:
                Button(UI.abandon, role: .destructive) { returnToList() }
            case .create(let preview):
                Button(promptTitle(action)) { confirm(preview) }
            }
            Button(UI.cancel, role: .cancel) {}
        } message: { action in
            Text(verbatim: promptMessage(action))
        }
    }

    private var valid: Bool { (try? MCPProposalDrafts.validate(title)) != nil }

    private func promptTitle(_ action: Prompt?) -> String {
        switch action {
        case .create(let preview): preview.recovering ? UI.finish : UI.submit
        case .abandon: UI.abandon
        case .remove, nil: discard
        }
    }

    private func promptMessage(_ action: Prompt) -> String {
        switch action {
        case .remove: return UI.confirm
        case .abandon: return UI.unsaved
        case .create(let preview):
            if preview.recovering { return UI.cleanup }
            var lines = [UI.destination, UI.invalidate]
            let details = metadata(.draft(preview.draft))
            if !details.isEmpty { lines.append(details) }
            if PlanDeadline.isDateOnly(preview.item) { lines.append(UI.allDay) }
            lines.append(preview.draft.title)
            return lines.joined(separator: UI.newline)
        }
    }

    private var sourceList: some View {
        VStack(alignment: .leading) {
            Text(UI.sources).font(.headline)
            ForEach(citations, id: \.source) { citation in
                let library = model?.shelves.first { $0.id == citation.source.library }?.displayName
                Text(verbatim: UI.source(library ?? citation.source.library.uuidString, title: citation.title))
                Text(verbatim: citation.source.document.uuidString)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func projectTitle(_ row: Row) -> String? {
        switch row {
        case .pending(let item): access?.activeProjects.first { $0.id == item.project }?.title
        case .draft(let item): item.projectTitle
        }
    }

    private func metadata(_ row: Row) -> String {
        let schedule = row.schedule
        var fields = [String]()
        if let day = schedule?.plannedDay { fields.append(UI.planned(day, time: schedule?.plannedTime)) }
        if let due = schedule?.dueAt { fields.append(UI.due(due)) }
        if let minutes = schedule?.estimatedMinutes { fields.append(UI.estimate(minutes)) }
        if row.sourceCount > .zero { fields.append(UI.sourceCount(row.sourceCount)) }
        return fields.joined(separator: UI.separator)
    }

    private func label(_ row: Row, expanded: Bool) -> some View {
        VStack(alignment: .leading) {
            if let project = projectTitle(row) {
                Text(verbatim: UI.project(project)).font(.headline).lineLimit(expanded ? nil : UI.lines)
            }
            Text(verbatim: row.title).lineLimit(expanded ? nil : UI.lines)
                .multilineTextAlignment(.leading)
            if row.schedule != nil || row.sourceCount > .zero {
                Text(verbatim: metadata(row)).font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func returnToList() {
        selected = nil
        title = ""
        citations.removeAll()
        issue = nil
    }

    private func choose(_ row: Row) {
        guard !busy else { return }
        title = row.title
        selected = row
        issue = nil
        notice = nil
        citations.removeAll()
        switch row {
        case .draft(let draft): citations = draft.citations ?? []
        case .pending(let proposal):
            guard let access, proposal.sources != nil else { return }
            busy = true
            let job = Task.detached(priority: .userInitiated) { try access.citations(for: proposal) }
            Task {
                defer { busy = false }
                do { citations = try await job.value }
                catch { issue = UI.sourceFailed }
            }
        }
    }

    private func prepare(_ draft: MCPProposalDrafts.Draft, in model: Workspace) {
        guard !busy, !changed, home == model.files.home, access == nil else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do { prompt = .create(try await MCPProposalTask.prepare(draft, in: model)) }
            catch { issue = (error as? Problem)?.localizedDescription ?? UI.failed }
        }
    }

    private func confirm(_ preview: MCPProposalTask) {
        guard !busy, !changed, let model, case .draft(let draft) = selected,
              access == nil, preview.draft.matches(draft) else { return }
        busy = true
        issue = nil
        Task {
            do {
                try await preview.confirm(in: model)
                returnToList()
                busy = false
                run()
                notice = preview.recovering ? UI.finished : UI.created
            } catch {
                busy = false
                issue = (error as? Problem)?.localizedDescription ?? UI.failed
            }
        }
    }

    private func run(_ row: Row? = nil, saving: Bool = false) {
        guard !busy else { return }
        busy = true
        issue = nil
        notice = nil
        let replacement = saving ? title : nil
        let job = Task.detached(priority: .userInitiated) { [home, access, citations] () throws -> [Row] in
            switch row {
            case .pending(let item):
                guard let access else { throw MCPPlanAuthorization.stale }
                try access.decide(item, action: replacement.map(MCPPlanAuthorization.Decision.approve) ?? .reject,
                                  home: home, approving: saving ? citations : nil)
            case .draft(let draft):
                try MCPProposalDrafts.change(draft, title: replacement, home: home)
            case nil: break
            }
            if let access { return try access.pending(home: home).map(Row.pending) }
            return try MCPProposalDrafts.load(home: home).map(Row.draft)
        }
        Task {
            defer { busy = false }
            do {
                rows = try await job.value
                returnToList()
            } catch {
                if case nil = row { rows.removeAll() }
                issue = (error as? Problem)?.localizedDescription ?? UI.failed
            }
        }
    }
}
