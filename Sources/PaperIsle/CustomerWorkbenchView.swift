import SwiftUI
import IsleCore
import OSLog

private enum DeskUI {
    static let projects = "客户项目", pending = CustomerWorkbench.Section.pending.rawValue
    static let deliveries = CustomerWorkbench.Section.deliveries.rawValue
    static let documents = CustomerWorkbenchPane.documents.rawValue
    static let projectsIcon = "square.stack.3d.up", pendingIcon = "checklist"
    static let deliveriesIcon = "checkmark.circle", documentsIcon = "doc.on.doc", arrow = "chevron.right"
    static let week = "只看本周", search = "搜索任务或项目路径", unavailable = "文档暂不可用"
    static let emptyProjects = "工作范围内没有项目", emptyPending = "没有未完成的任务"
    static let emptyDeliveries = "暂无已记录完成时间的成果", emptyDocuments = "暂无关联文档"
    static let noMatch = "没有匹配项", unscheduled = "未排期"
    static let missing = "知识库未挂载或文档已移除", more = "查看全部"
    static let projectHelp = "进度按非临时末级任务计算，排除取消项。含子文件夹和空项目。"
    static let pendingHelp = "统计所有未完成任务，补充的上级标题不计数。今日待办含逾期、今日截止和今日计划，按任务去重。"
    static let deliveryHelp = "各组按最近完成时间从新到旧排列。含已交付的父任务和临时工作，补充的上级标题不计数。本周从本地周一零点算起。"
    static let documentHelp = "按知识库和文档标识合并项目关联与任务来源，优先显示可以打开的文档。"
    static let row: CGFloat = 44, previewRow: CGFloat = 38, heading: CGFloat = 36
    static let maxPreview = 4, minPreview = 1, bands: CGFloat = 2
    static let singleLine = 1, iconWidth: CGFloat = 18, bar: CGFloat = 54
    static let separator = PlanReport.Format.separator
    static func progress(_ project: CustomerWorkbench.Project) -> String {
        project.total == .zero ? "无进度" : "\(project.finished)/\(project.total)"
    }
    static func activity(_ project: CustomerWorkbench.Project) -> String {
        "待办 \(project.pending) · 交付 \(project.delivered)"
    }
    static func focus(_ board: CustomerWorkbench) -> String {
        "今日 \(board.today) · 逾期 \(board.overdue)"
    }
    static func recent(_ count: Int) -> String { "本周 \(count)" }
    static func accessible(_ count: Int) -> String { "可打开 \(count)" }
    static func found(_ count: Int) -> String { "\(count) 项" }
    static func due(_ date: Date) -> String { "截止 " + date.formatted(OmniTodayUI.dateTime) }
}

struct CustomerWorkbenchView: View {
    private typealias UI = DeskUI
    private typealias Pane = CustomerWorkbenchPane
    private typealias Documents = CustomerWorkbenchDocuments
    private typealias Row = OmniProjectIndex.Row
    private typealias Project = CustomerWorkbench.Project

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let key: CustomerWorkbenchKey
    let board: CustomerWorkbench
    let projectIDs: [String]
    @Binding var pane: CustomerWorkbenchPane
    let selectProject: (String) -> Void
    let edit: (PlanItem) -> Void
    @UIState private var actionError: String?
    @UIState private var documentPage: (input: DocumentRequest, value: Documents)?
    @UIState private var documentFailure: (input: DocumentRequest, message: String)?

    private struct DocumentRequest: Equatable, Sendable {
        let version: UUID
        let folderID: String
        let sources: CustomerSources
        let revisions: [Documents.Revision]
    }

    private var documentRequest: DocumentRequest {
        DocumentRequest(version: key.version, folderID: key.folderID, sources: key.sources,
                        revisions: model.shelves.map(Documents.Revision.init))
    }

    private var current: Bool {
        model.omniEnabled && !model.inProgress && store.issue == nil && key.version == store.generation
            && key.folderID == board.folderID && key.sources == board.sources && key.zone == .current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            if let actionError {
                Text(verbatim: actionError).font(.callout).foregroundStyle(.red)
            }
            if pane == .overview {
                ProjectReviewButton(model: model, folder: key.folderID).disabled(!current)
                let request = documentRequest
                GeometryReader { geometry in
                    let height = max(.zero, geometry.size.height - MistLayout.interval) / UI.bands
                    let room = height - UI.heading - MistLayout.gap
                    let count = min(UI.maxPreview, max(UI.minPreview, Int(room / UI.previewRow)))
                    ScrollView {
                        VStack(spacing: MistLayout.interval) {
                            HStack(spacing: MistLayout.interval) {
                                projects(count)
                                pending(count)
                            }.frame(minHeight: height)
                            HStack(spacing: MistLayout.interval) {
                                deliveries(count)
                                documents(request, count)
                            }.frame(minHeight: height)
                        }
                    }
                }
                .task(id: request) { await loadDocuments(request) }
            } else {
                CustomerWorkbenchList(board: board, pane: pane, project: projectLine, task: taskLine)
                    .id(pane)
            }
        }
        .onChange(of: pane) { _, _ in actionError = nil }
    }

    private func projects(_ count: Int) -> some View {
        tile(UI.projects, symbol: UI.projectsIcon, count: board.projects.count, pane: .projects,
             detail: UI.more, help: UI.projectHelp) {
            if board.projects.isEmpty { empty(UI.emptyProjects) }
            ForEach(board.projects.prefix(count)) { project in projectLine(project) }
        }
    }

    private func pending(_ count: Int) -> some View {
        tile(UI.pending, symbol: UI.pendingIcon, count: board.pending.count, pane: .pending,
             detail: UI.focus(board), help: UI.pendingHelp) {
            if board.pending.isEmpty { empty(UI.emptyPending) }
            PlannerTaskRows(Array(board.pending.prefix(count)), hierarchy: board.hierarchy, item: \.item) { row in
                taskLine(row)
            }
        }
    }

    private func deliveries(_ count: Int) -> some View {
        tile(UI.deliveries, symbol: UI.deliveriesIcon, count: board.deliveries.count, pane: .deliveries,
             detail: UI.recent(board.thisWeek), help: UI.deliveryHelp) {
            if board.deliveries.isEmpty { empty(UI.emptyDeliveries) }
            PlannerTaskRows(Array(board.deliveries.prefix(count)), hierarchy: board.hierarchy, item: \.item) { row in
                taskLine(row)
            }
        }
    }

    private func documents(_ input: DocumentRequest, _ count: Int) -> some View {
        let result = documentPage?.input == input ? documentPage?.value : nil
        return tile(UI.documents, symbol: UI.documentsIcon, count: result?.rows.count, pane: .documents,
                    detail: result.map { UI.accessible($0.available) } ?? "", help: UI.documentHelp) {
            if let result {
                if result.rows.isEmpty { empty(UI.emptyDocuments) }
                ForEach(result.rows.prefix(count)) { row in
                    let title = row.available ? row.title : UI.unavailable
                    let location = row.available ? row.location : UI.missing
                    Button {
                        guard current, input == documentRequest else { return }
                        do {
                            try row.reveal(in: model, store: store, version: input.version,
                                           revisions: input.revisions)
                        } catch { actionError = error.localizedDescription }
                    } label: {
                        line(title, subtitle: location) { EmptyView() }
                    }
                    .buttonStyle(.plain).disabled(!row.available)
                    .help([title, location, row.source.description].joined(separator: UI.separator))
                }
            } else if let failure = documentFailure, failure.input == input {
                empty(failure.message).help(failure.message)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: UI.row)
            }
        }
    }

    private func tile<Rows: View>(_ title: String, symbol: String, count: Int?, pane target: Pane,
                                  detail: String, help: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: .zero) {
            Button { pane = target } label: {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: symbol).foregroundStyle(Ink.accent).frame(width: UI.iconWidth)
                    Text(title).font(.headline)
                    if let count {
                        Text(count.formatted()).font(.headline.monospacedDigit()).foregroundStyle(Ink.accent)
                    }
                    Spacer(minLength: .zero)
                    Text(detail).font(.caption).foregroundStyle(Ink.secondary)
                    Image(systemName: UI.arrow).font(.caption).foregroundStyle(Ink.secondary)
                }.lineLimit(UI.singleLine).frame(height: UI.heading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(help)
            Divider()
            rows()
            Spacer(minLength: MistLayout.verticalInset)
        }
        .padding(.horizontal, PlannerLayout.gap)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.edge) }
    }

    private func empty(_ message: String) -> some View {
        Text(verbatim: message).font(.callout).foregroundStyle(Ink.secondary)
            .frame(maxWidth: .infinity, minHeight: UI.row, alignment: .leading)
    }

    private func line<Trailing: View>(_ title: String, subtitle: String,
                                      @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: MistLayout.interval) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: title).font(.body.weight(.medium)).truncationMode(.middle)
                Text(verbatim: subtitle).font(.caption).foregroundStyle(Ink.secondary).truncationMode(.middle)
            }
            Spacer(minLength: .zero)
            trailing().fixedSize()
        }
        .lineLimit(UI.singleLine).frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: pane == .overview ? UI.previewRow : UI.row).contentShape(Rectangle())
    }

    private func projectLine(_ project: Project) -> some View {
        Button {
            guard current else { return }
            do {
                try store.checkRevision(key.version)
                selectProject(project.id)
            } catch { actionError = error.localizedDescription }
        } label: {
            line(pane == .overview ? project.relativePath : project.path, subtitle: UI.activity(project)) {
                VStack(alignment: .trailing, spacing: MistLayout.compact) {
                    Text(UI.progress(project)).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                    if project.total > .zero {
                        ProgressView(value: Double(project.finished), total: Double(project.total))
                            .progressViewStyle(.linear).tint(Ink.completion).frame(width: UI.bar)
                    }
                }
            }
        }
        .buttonStyle(.plain).help(project.path + UI.separator + UI.projectHelp)
    }

    private func taskLine(_ row: Row) -> some View {
        let item = row.item
        let timing: String
        if let completed = item.completed, item.status == .done {
            timing = pane == .overview ? completed.formatted(Desktop.dateFormat)
                : PlanReport.Format.date(completed, time: true)
        } else if let group = row.todayGroup {
            timing = group.label
        } else if let schedule = row.schedule {
            timing = pane == .overview ? schedule.label : schedule.fullLabel
        } else {
            timing = item.due.map(UI.due) ?? UI.unscheduled
        }
        let source = board.sources == .all ? item.origin.label : nil
        let subtitle = [source, item.extra ? PlanReport.Format.temporary : nil, board.path(for: row)]
            .compactMap { $0 }.joined(separator: UI.separator)
        let completion = item.completed.map { PlanReport.Format.date($0, time: true) }
        let hint = [item.title, subtitle, completion ?? row.schedule?.fullLabel, item.due.map(UI.due)]
            .compactMap { $0 }.joined(separator: UI.separator)
        return Button {
            guard current else { return }
            do {
                try store.checkRevision(key.version)
                edit(item)
            } catch { actionError = error.localizedDescription }
        } label: {
            line(item.title, subtitle: subtitle) {
                Text(verbatim: timing).font(.caption.monospacedDigit())
                    .foregroundStyle(row.todayGroup == .overdue ? PlanCalendarLayout.amber : Ink.secondary)
            }
        }
        .buttonStyle(.plain).help(hint)
    }

    private func loadDocuments(_ input: DocumentRequest) async {
        guard let catalog = store.catalog, input == documentRequest else { return }
        if documentPage?.input == input { return }
        documentFailure = nil
        let items = store.items, links = store.projectDocuments, scope = store.preferences.workScope
        let directories = store.directories[input.folderID] ?? []
        let shelves = model.shelves, indexes = model.indexes
        let job = Task.detached(priority: .userInitiated) { [projectIDs] in
            try Documents(projectIDs: projectIDs, folderID: input.folderID, sources: input.sources,
                          catalog: catalog, workScope: scope, documents: links, items: items,
                          shelves: shelves, indexes: indexes, directories: directories)
        }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await job.value },
                                                               onCancel: { job.cancel() })
            guard !Task.isCancelled, input == documentRequest else { return }
            documentPage = (input, value)
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == documentRequest else { return }
            documentFailure = (input, error.localizedDescription)
            Desktop.log.warning("Customer document preview unavailable")
        }
    }
}

private struct WorkbenchSearchInput: Equatable, Sendable {
    let snapshot: UUID
    let query: String
    let pane: CustomerWorkbenchPane
    let thisWeek: Bool
}

private enum WorkbenchSearchResults: Sendable {
    case projects([CustomerWorkbench.Project])
    case tasks([OmniProjectIndex.Row])
    var count: Int {
        switch self {
        case .projects(let values): values.count
        case .tasks(let values): values.count
        }
    }
}

/// Detail searches never mutate the project outline, its date scope, or the
/// set of IDs used by the document tab and report actions.
private struct CustomerWorkbenchList<ProjectLine: View, TaskLine: View>: View {
    private typealias UI = DeskUI

    let board: CustomerWorkbench
    let pane: CustomerWorkbenchPane
    let project: (CustomerWorkbench.Project) -> ProjectLine
    let task: (OmniProjectIndex.Row) -> TaskLine
    @UIState private var query = ""
    @UIState private var thisWeek = false
    @UIState private var rendered: (input: WorkbenchSearchInput, results: WorkbenchSearchResults)?
    @UIState private var issue: (input: WorkbenchSearchInput, message: String)?

    private var request: WorkbenchSearchInput {
        WorkbenchSearchInput(snapshot: board.id, query: query, pane: pane, thisWeek: thisWeek)
    }

    var body: some View {
        let input = request
        let results = rendered?.input == input ? rendered?.results : nil
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.interval) {
                PlanChoiceSearch(text: $query, prompt: pane == .projects ? PlanChoiceLayout.searchHint : UI.search)
                if pane == .deliveries {
                    Toggle(UI.week, isOn: $thisWeek).toggleStyle(.checkbox).fixedSize().help(UI.deliveryHelp)
                }
                if let results {
                    Text(UI.found(results.count)).foregroundStyle(Ink.secondary).monospacedDigit().fixedSize()
                }
            }
            if let issue, issue.input == input {
                Text(verbatim: issue.message).foregroundStyle(.red)
            } else if let results {
                if results.count == .zero {
                    Text(empty).foregroundStyle(Ink.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: .zero) {
                            switch results {
                            case .projects(let rows):
                                ForEach(rows) { row in project(row); Divider() }
                            case .tasks(let rows):
                                PlannerTaskRows(rows, hierarchy: board.hierarchy, item: \.item) { row in
                                    VStack(alignment: .leading, spacing: .zero) {
                                        task(row)
                                        Divider()
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .task(id: input) { await load(input) }
    }

    private var empty: String {
        if !query.clean.isEmpty { return UI.noMatch }
        switch pane {
        case .projects: return UI.emptyProjects
        case .pending: return UI.emptyPending
        default: return UI.emptyDeliveries
        }
    }

    private func load(_ input: WorkbenchSearchInput) async {
        let job = Task.detached(priority: .userInitiated) { [board, input] () throws -> WorkbenchSearchResults in
            guard PlanChoiceLayout.valid(input.query) else { throw Problem(PlanChoiceLayout.invalidSearch) }
            if !input.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            switch input.pane {
            case .projects: return try .projects(board.matchingProjects(query: input.query))
            case .pending: return try .tasks(board.results(.pending, query: input.query))
            case .deliveries:
                return try .tasks(board.results(input.thisWeek ? .thisWeek : .deliveries, query: input.query))
            default: throw PlanPolicy.invalid
            }
        }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await job.value },
                                                               onCancel: { job.cancel() })
            guard !Task.isCancelled, input == request else { return }
            issue = nil
            rendered = (input, value)
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == request else { return }
            issue = (input, error.localizedDescription)
        }
    }
}
