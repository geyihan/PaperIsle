import AppKit
import SwiftUI
import CoreTransferable
import IsleCore

enum TaskBoardUI {
    static let title = "任务看板", icon = "rectangle.split.3x1"
    static let views = "任务看板、四象限与甘特图"
    static let key: KeyEquivalent = "5", shortcut = "任务看板 ⌥⌘5"
    static let hint = "拖到卡片前或列尾排序 · 仅更改本机位置，不改变排期、完成状态和外部标签"
    static let minWidth: CGFloat = 218, maxWidth: CGFloat = 360, searchWidth: CGFloat = 280
    static let settingsWidth: CGFloat = 530, nameWidth: CGFloat = 122
    static let defaultLimit = 5, titleLines = 3, single = 1
    static let maxMatches = 40
    static let bindingWidth: CGFloat = 396, bindingHeight: CGFloat = 245
    static let delay = Duration.milliseconds(140)
    static let minimumRefresh: TimeInterval = 0.25
}

struct TaskBoardTransfer: Codable, Transferable {
    let boardSession: UUID
    let instance: UUID
    private static let maxBytes = 160

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .paperIslePlanSchedule) { value in
            try JSONEncoder().encode(value)
        } importing: { bytes in
            guard !bytes.isEmpty, bytes.count <= maxBytes else { throw TaskBoardPolicy.stale }
            return try JSONDecoder().decode(Self.self, from: bytes)
        }.visibility(.ownProcess)
    }

    static func resolve(_ values: [Self], on session: UUID) throws -> UUID {
        guard values.count == TaskBoardUI.single, let payload = values.first,
              payload.boardSession == session else { throw TaskBoardPolicy.stale }
        return payload.instance
    }
}

struct TaskBoardUndo {
    let instance: UUID
    let version: UUID
    let enabled: Bool
    let before: TaskBoardState
    let after: TaskBoardState

    func restoring(_ state: TaskBoardState, scope: TaskBoardScope,
                   projection: TaskBoardProjection) throws -> TaskBoardState {
        guard version == scope.version, enabled == scope.enabled,
              state == after, after.revision != nil,
              projection.displayed.contains(instance), projection.location[instance] != nil else {
            throw TaskBoardPolicy.stale
        }
        var next = state
        next.columns = before.columns
        try next.validate()
        return next
    }
}

struct TaskBoardView: View {
    typealias UI = TaskBoardUI
    struct Input: Equatable, Sendable {
        let version: UUID
        let enabled: Bool
        let filter: PlanFilter
        let rules: ActionRules
        let zone: TimeZone
        let clock: Date
    }
    struct Request: Equatable, Sendable {
        let input: Input
        let query: String
        let reload: UUID

        // Keep scroll positions through a minute tick or a local move. A
        // different scope, authorization, search or plan must hide old rows.
        func keepsLayout(for next: Self) -> Bool {
            input.version == next.input.version && input.enabled == next.input.enabled &&
                input.filter == next.input.filter && input.rules == next.input.rules &&
                input.zone == next.input.zone && query == next.query
        }
    }
    struct Page: Identifiable, Sendable {
        let id = UUID()
        let request: Request
        let scope: TaskBoardScope
        let snapshot: TaskBoardArchive.Snapshot
        let projection: TaskBoardProjection
    }

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let filter: PlanFilter
    let clearSelection: () -> Void
    let edit: (PlanItem) -> Void
    var reader = OmniPlanReader()
    var sheetChanged: (Bool) -> Void = { _ in }
    @UIState private var query = ""
    @UIState private var reload = UUID()
    @UIState private var clock = Date()
    @UIState private var page: Page?
    @UIState private var configuration: Page?
    @UIState private var problem: String?
    @UIState private var showDone = false
    @UIState private var undo: TaskBoardUndo?
    @UIState private var proposal: TaskBoardTagPlan?
    @UIState private var tagPage: UUID?
    @UIState private var tagResult: String?
    @UIState private var choices = TaskBoardTags()

    var archive: TaskBoardArchive { .init(home: store.reportHome) }
    var request: Request {
        Request(input: Input(version: store.generation, enabled: model.omniEnabled, filter: filter,
                             rules: model.planner.actions.values.rules, zone: .current, clock: clock),
                query: query, reload: reload)
    }

    var body: some View {
        let current = request
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                TextField("搜索任务、上级或项目", text: $query)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: UI.searchWidth)
                if !query.isEmpty {
                    Button("清空搜索", systemImage: "xmark.circle") { query = "" }.labelStyle(.iconOnly)
                }
                if !filter.selected.isEmpty { Button("清除分组筛选", action: clearSelection) }
                Spacer()
                if let undo, let page, page.request == current, page.projection.displayed.contains(undo.instance) {
                    Button("撤销上次移动", systemImage: "arrow.uturn.backward") {
                        restore(undo, page: page)
                    }.labelStyle(.iconOnly).help("撤销上次看板移动")
                }
                Toggle("显示已完成", isOn: $showDone)
                Button("列设置…", systemImage: "slider.horizontal.3") {
                    choices = TaskBoardTags(catalog: model.omniEnabled ? store.catalog : nil,
                                            preferences: store.preferences, rules: current.input.rules)
                    configuration = page
                }
                    .disabled(page?.request != current)
            }
            if let tagResult { Text(tagResult).font(.callout).foregroundStyle(Ink.secondary) }
            if let problem {
                HStack {
                    Text(problem).foregroundStyle(.red).lineLimit(UI.titleLines)
                    Button("重新载入") { store.reload(); reload = UUID() }
                }
            }
            if let page, page.request.keepsLayout(for: current) {
                if page.projection.displayed.isEmpty || (!showDone && page.projection.lanes.allSatisfy({ $0.shown.isEmpty })) {
                    Text("当前条件下没有可见任务").foregroundStyle(Ink.secondary)
                }
                columns(page).disabled(page.request != current)
            } else if problem == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(MistLayout.interval)
        .task(id: current) {
            await load(current)
            guard !Task.isCancelled, request == current else { return }
            // Keep the normal availability heartbeat, but don't wait a full
            // minute when a card starts or ends just after the last tick.
            let heartbeat = current.input.clock.addingTimeInterval(ActionRules.Limits.tick)
            let next = min(heartbeat, page?.scope.nextChange ?? heartbeat)
            do { try await Task.sleep(for: .seconds(max(UI.minimumRefresh, next.timeIntervalSinceNow))) }
            catch { return }
            if !Task.isCancelled, request == current { refreshClock() }
        }
        .task(id: page?.id) {
            guard let page else { return }
            do {
                try await LocalArchiveFile<TaskBoardPolicy>.monitor(home: store.reportHome,
                    allowMissing: page.snapshot.state.revision == nil) { try archive.check(page.snapshot) }
            } catch {
                guard !Task.isCancelled, self.page?.id == page.id, page.request == request else { return }
                do {
                    try archive.check(page.snapshot)
                    self.page = nil
                    problem = TaskBoardPolicy.unavailable.localizedDescription
                } catch { reload = UUID() }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in refreshClock() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshClock() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in refreshClock() }
        .onChange(of: configuration != nil || proposal != nil) { _, presented in
            sheetChanged(presented)
            if !presented { refreshClock() }
        }
        .onDisappear { sheetChanged(false) }
        .sheet(item: $configuration) { captured in
            if captured.request == current, page?.id == captured.id {
                TaskBoardSettings(state: captured.snapshot.state, choices: choices) { state in
                    try check(captured)
                    let prior = captured.snapshot.state.columns
                    for column in state.columns {
                        guard let binding = column.tag,
                              prior.first(where: { $0.id == column.id })?.tag != binding else { continue }
                        try model.planner.actions.checkRevision()
                        guard model.omniEnabled, choices.available[binding] != nil else { throw TaskBoardTags.invalid }
                    }
                    _ = try archive.save(state, replacing: captured.snapshot, store: store, version: captured.scope.version)
                    reload = UUID()
                }
            } else {
                Button("看板已变化，关闭列设置") { configuration = nil }
            }
        }
        .sheet(item: $proposal) { plan in
            if model.omniEnabled && plan.permit.current && page?.request == current && tagPage == page?.id {
                TaskBoardTagConfirmation(plan: plan) {
                    guard proposal?.id == plan.id, let page, tagPage == page.id else { throw TaskBoardPolicy.stale }
                    try check(page)
                    defer { model.updateOmniRefresh() }
                    try await plan.submit(store: store, settings: model.planner.actions, sync: model.omniRefresh,
                        preferences: { model.extensions }, reader: reader, checkAccess: {
                            let stamp = MaterialReviewStamp(model, customer: nil)
                            guard stamp.enabled else { throw OmniSafety.stale }
                            try stamp.checkAccess(model.files)
                        }, links: {
                            model.taskLinks.reload()
                            if let issue = model.taskLinks.issue { throw Problem(issue) }
                            return model.taskLinks.items
                        })
                    proposal = nil
                    tagResult = "已写入并核对 OmniFocus 标签。看板撤销仅还原本机位置。"
                }
            } else {
                Button("任务或授权已变化，关闭预览") { proposal = nil }
            }
        }
        .onChange(of: model.omniEnabled) { _, _ in
            configuration = nil
            proposal = nil
            choices = .init()
            tagResult = nil
        }
    }

    private func refreshClock() {
        guard configuration == nil, proposal == nil else { return }
        clock = .now
    }

    func check(_ captured: Page) throws {
        guard page?.id == captured.id, captured.request == request, store.issue == nil,
              !model.inProgress, !model.omniWrites.busy else { throw TaskBoardPolicy.stale }
        try store.checkRevision(captured.scope.version)
        try archive.check(captured.snapshot)
    }

    private func load(_ value: Request) async {
        let items = store.items, prefs = store.preferences, dependencies = store.dependencies
        let catalog = value.input.enabled ? store.catalog : nil
        let cached = page?.request.input == value.input ? page?.scope : nil
        let file = archive
        let task = Task.detached(priority: .userInitiated) {
            if !value.query.isEmpty { try await Task.sleep(for: UI.delay) }
            let snapshot = try file.read()
            let scope = try cached ?? TaskBoardScope(items: items, catalog: catalog, version: value.input.version,
                enabled: value.input.enabled, preferences: prefs, dependencies: dependencies,
                rules: value.input.rules, filter: value.input.filter, now: value.input.clock)
            let projection = try TaskBoardProjection(scope: scope, state: snapshot.state, query: value.query)
            return Page(request: value, scope: scope, snapshot: snapshot, projection: projection)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                               onCancel: { task.cancel() })
            guard !Task.isCancelled, value == request else { return }
            if let undo, undo.version != result.scope.version || undo.enabled != result.scope.enabled ||
                undo.after != result.snapshot.state { self.undo = nil }
            page = result
            problem = nil
        } catch {
            if !Task.isCancelled && value == request { page = nil; problem = error.localizedDescription }
        }
    }

    private func columns(_ page: Page) -> some View {
        GeometryReader { geometry in
            let count = CGFloat(page.projection.lanes.count + (showDone ? UI.single : .zero))
            let available = (geometry.size.width + MistLayout.interval) / count - MistLayout.interval
            let width = min(UI.maxWidth, max(UI.minWidth, available))
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: MistLayout.interval) {
                    ForEach(page.projection.lanes) { lane in
                        column(page, lane: lane)
                            .frame(width: width, height: geometry.size.height)
                    }
                    if showDone {
                        column(page, lane: nil)
                            .frame(width: width, height: geometry.size.height)
                    }
                }
            }
        }
    }

    private func column(_ page: Page, lane: TaskBoardProjection.Lane?) -> some View {
        let ids = lane?.shown ?? page.projection.done
        let title = lane?.column.title ?? TaskBoardPolicy.finished
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(verbatim: title).font(.headline).lineLimit(UI.single).help(title)
                Spacer()
                Text(ids.count.formatted()).monospacedDigit().foregroundStyle(Ink.secondary)
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            if let lane {
                Text(lane.column.limit.map { "范围内 \(lane.all.count) / \($0) · 在制上限" } ?? "范围内 \(lane.all.count) · 无上限")
                    .font(.caption).foregroundStyle(lane.full ? Color.orange : Ink.secondary)
            } else { Text("不占用在制名额").font(.caption).foregroundStyle(Ink.secondary) }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    if ids.isEmpty {
                        Text("暂无任务").foregroundStyle(Ink.secondary).frame(maxWidth: .infinity)
                    }
                    ForEach(ids, id: \.self) { id in
                        if let row = page.scope.cards[id] {
                            if let lane {
                                let token = TaskBoardTransfer(boardSession: page.id, instance: id)
                                card(row, page: page, lane: lane)
                                    .draggable(token)
                                    .dropDestination(for: TaskBoardTransfer.self) { values, _ in
                                        move(values, page: page, lane: lane.id, before: id)
                                    }
                            } else { card(row, page: page, lane: nil) }
                        }
                    }
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.chrome, in: RoundedRectangle(cornerRadius: MistLayout.sidebarRadius))
        .dropDestination(for: TaskBoardTransfer.self) { values, _ in
            guard let lane else { return false }
            return move(values, page: page, lane: lane.id, before: nil)
        }
    }

    @discardableResult
    private func move(_ values: [TaskBoardTransfer], page: Page, lane: TaskBoardLane, before: UUID?) -> Bool {
        do {
            let id = try TaskBoardTransfer.resolve(values, on: page.id)
            try check(page)
            let next = try page.projection.moving(id, to: lane, before: before)
            guard next != page.snapshot.state else { return false }
            let saved = try archive.save(next, replacing: page.snapshot, store: store, version: page.scope.version)
            undo = .init(instance: id, version: page.scope.version, enabled: page.scope.enabled,
                         before: page.snapshot.state, after: saved.state)
            reload = UUID()
            return true
        } catch { problem = error.localizedDescription; return false }
    }

    private func restore(_ undo: TaskBoardUndo, page: Page) {
        do {
            try check(page)
            let next = try undo.restoring(page.snapshot.state, scope: page.scope, projection: page.projection)
            _ = try archive.save(next, replacing: page.snapshot, store: store, version: page.scope.version)
            self.undo = nil
            reload = UUID()
        } catch { problem = error.localizedDescription }
    }

    @ViewBuilder private func operations(_ id: UUID, page: Page, lane: TaskBoardProjection.Lane) -> some View {
        let token = TaskBoardTransfer(boardSession: page.id, instance: id)
        if let index = page.projection.ordinal[id] {
            let previous = index - UI.single, next = index + UI.single
            Button("上移") {
                guard lane.shown.indices.contains(previous) else { return }
                move([token], page: page, lane: lane.id, before: lane.shown[previous])
            }.disabled(!lane.shown.indices.contains(previous))
            Button("下移") {
                guard lane.shown.indices.contains(next) else { return }
                let following = next + UI.single
                move([token], page: page, lane: lane.id,
                     before: lane.shown.indices.contains(following) ? lane.shown[following] : nil)
            }.disabled(!lane.shown.indices.contains(next))
        }
        Divider()
        ForEach(page.projection.lanes) { target in
            if target.id != lane.id {
                Button("移到「\(target.column.title)」\(target.full ? "（已满）" : "")") {
                    move([token], page: page, lane: target.id, before: nil)
                }.disabled(target.full)
            }
        }
        if lane.column.tag != nil, page.scope.enabled, let row = page.scope.cards[id],
           row.item.origin == .omniFocus {
            Divider()
            Button("将本列标签写入 OmniFocus…") {
                do {
                    tagResult = nil
                    try check(page)
                    guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                    guard !model.omniRefresh.requiresRefresh else { throw OmniWritePolicy.pending }
                    let plan = try TaskBoardTagPlan(item: row.item, lane: lane.id, projection: page.projection,
                        snapshot: page.snapshot, version: page.scope.version, store: store, settings: model.planner.actions,
                        permit: model.omniRefresh.permit)
                    tagPage = page.id
                    proposal = plan
                } catch { problem = error.localizedDescription }
            }
        }
    }

    private func card(_ row: TaskBoardScope.Card, page: Page, lane: TaskBoardProjection.Lane?) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(alignment: .top) {
                Button {
                    do { try check(page); edit(row.item) }
                    catch { problem = error.localizedDescription }
                } label: {
                    Text(verbatim: row.item.title).lineLimit(UI.titleLines).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(row.item.title)
                if let lane {
                    Menu("移动卡片", systemImage: "ellipsis.circle") {
                        operations(row.id, page: page, lane: lane)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().labelStyle(.iconOnly)
                }
            }
            if let parent = row.parent {
                Label(parent, systemImage: "arrow.turn.down.right").lineLimit(UI.single)
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            Text(verbatim: row.item.project?.fullName ?? row.item.origin.label)
                .font(.caption).foregroundStyle(Ink.secondary).lineLimit(UI.single)
            HStack {
                Text(row.finished ? TaskBoardPolicy.finished : row.action?.boardLabel ?? PlanPolicy.unknown)
                Spacer()
                if let date = row.deadline { Text(date, style: .date) }
            }.font(.caption).foregroundStyle(Ink.accent)
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: MistLayout.gap))
        .overlay(RoundedRectangle(cornerRadius: MistLayout.gap).stroke(Ink.edge).allowsHitTesting(false))
    }
}

private extension ActionState {
    var boardLabel: String {
        switch self {
        case .ready: "可执行"
        case .waiting: "等待回复"
        case .blocked: "受阻"
        case .deferred: "已延后"
        case .paused: "暂停"
        case .unknown: "状态未知"
        }
    }
}

struct TaskBoardSettings: View {
    typealias UI = TaskBoardUI
    @UIState var state: TaskBoardState
    var choices = TaskBoardTags()
    let save: (TaskBoardState) throws -> Void
    @UIState private var picking: TaskBoardLane?
    @UIState private var issue: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("看板列设置").font(.title2.bold())
            Text("在制上限按整个工作范围计算。调低上限不会移走已有任务。")
                .font(.callout).foregroundStyle(Ink.secondary)
            if !choices.ordered.isEmpty || state.columns.contains(where: { $0.tag != nil }) {
                Text("标签绑定仅保存在本机。移动不写入 OmniFocus，需从卡片菜单单独确认。")
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
            ForEach(state.columns.indices, id: \.self) { index in
                let column = state.columns[index]
                HStack {
                    TextField(column.id.name, text: $state.columns[index].title)
                        .frame(width: UI.nameWidth).accessibilityLabel(column.id.name + "列名")
                    Toggle("限制在制", isOn: Binding(get: { column.limit != nil }, set: {
                        state.columns[index].limit = $0 ? UI.defaultLimit : nil
                    }))
                    if let limit = column.limit {
                        Stepper("\(limit) 项", value: Binding(get: { limit }, set: {
                            state.columns[index].limit = $0
                        }), in: TaskBoardPolicy.capacity)
                    }
                    Spacer()
                    Button("前移", systemImage: "chevron.up") {
                        if index > .zero { state.columns.swapAt(index, index - UI.single) }
                    }.labelStyle(.iconOnly).disabled(index == .zero)
                    Button("后移", systemImage: "chevron.down") {
                        if index < state.columns.count - UI.single { state.columns.swapAt(index, index + UI.single) }
                    }.labelStyle(.iconOnly).disabled(index == state.columns.count - UI.single)
                }
                if !choices.ordered.isEmpty || column.tag != nil {
                    HStack {
                        Button("绑定标签…") { picking = column.id }
                            .disabled(choices.ordered.isEmpty)
                        Text(verbatim: column.tag.map { choices.available[$0]?.tag.fullName ?? "绑定不可用" } ?? "未绑定")
                            .lineLimit(UI.single).truncationMode(.middle)
                        Spacer()
                        if column.tag != nil { Button("解除绑定") { state.columns[index].tag = nil } }
                    }.font(.callout)
                }
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try state.validate(); try save(state); dismiss() }
                    catch { issue = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: UI.settingsWidth)
        .sheet(item: $picking) { lane in
            TaskBoardTagPicker(choices: choices, used: Set(state.columns.filter { $0.id != lane }.compactMap(\.tag))) { tag in
                if let i = state.columns.firstIndex(where: { $0.id == lane }) { state.columns[i].tag = tag }
                picking = nil
            }
        }
    }
}

private struct TaskBoardTagPicker: View {
    typealias UI = TaskBoardUI
    let choices: TaskBoardTags
    let used: Set<String>
    let pick: (String) -> Void
    @UIState private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let valid = (try? PlanPolicy.checkInput(query, "标签搜索", limit: PlanPolicy.maxTitle)) != nil
        let needle = valid ? query.clean : ""
        let results = Array(choices.ordered.lazy.filter {
            valid && (needle.isEmpty || $0.tag.fullName.localizedCaseInsensitiveContains(needle))
        }.prefix(UI.maxMatches + UI.single))
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("选择 OmniFocus 标签").font(.headline)
            TextField("搜索标签路径", text: $query)
            if results.isEmpty { Text("未找到可用的活动标签").foregroundStyle(Ink.secondary) }
            List(results.prefix(UI.maxMatches)) { choice in
                Button { pick(choice.id) } label: {
                    Text(verbatim: choice.tag.fullName).frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(used.contains(choice.id))
            }.frame(height: UI.bindingHeight)
            HStack {
                if results.count > UI.maxMatches { Text("仅显示前 \(UI.maxMatches) 项，请缩小搜索范围。") }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding().frame(width: UI.bindingWidth)
    }
}

private struct TaskBoardTagConfirmation: View {
    let plan: TaskBoardTagPlan
    let submit: () async throws -> Void
    @UIState private var busy = false
    @UIState private var issue: String?
    @Environment(\.dismiss) private var dismiss

    private func labels(_ tags: [PlanFacet]) -> String {
        tags.isEmpty ? "无" : tags.map(\.fullName).joined(separator: "、")
    }

    var body: some View {
        let change = plan.command
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("确认写入 OmniFocus 标签").font(.title3.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    Text(verbatim: plan.item.title).font(.headline)
                    Text(verbatim: plan.item.project?.fullName ?? PlanPolicy.unknown)
                    Divider()
                    LabeledContent("添加", value: labels(change.before.contains(change.chosen.id) ? [] : [change.chosen.tag]))
                    LabeledContent("移除", value: labels(change.removed.map(\.tag)))
                    LabeledContent("保留", value: labels(plan.item.tags.filter { change.after.contains($0.id) }))
                }
            }.frame(maxHeight: TaskBoardUI.bindingHeight)
            Text("只更改这一个任务的看板标签。撤销卡片移动不会撤销外部标签。")
                .foregroundStyle(Ink.secondary)
            if let issue { Text(issue).foregroundStyle(.red) }
            HStack {
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(issue == nil ? "取消" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认写入 OmniFocus") {
                    guard !busy, issue == nil else { return }
                    busy = true
                    Task { @MainActor in
                        defer { busy = false }
                        do { try await submit() } catch { issue = error.localizedDescription }
                    }
                }.disabled(issue != nil).themedPrimary()
            }
        }.padding().frame(width: TaskBoardUI.settingsWidth)
            .disabled(busy).interactiveDismissDisabled(busy)
    }
}
