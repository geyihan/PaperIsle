import SwiftUI
import IsleCore

extension PlannerListHierarchy {
    /// ActionSnapshot already validated the complete directory. A review
    /// lists only leaf actions, so show context without changing its order.
    static func projectReview(items: [PlanItem], catalog: OmniCatalog, work: PlanWorkScope.Resolution,
                              allowed: Set<String>?) throws -> Self {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        guard !catalog.parents.isEmpty, allowed?.isEmpty != true else { return .empty }
        let visible = try items.filter { item in
            try Task.checkCancellation()
            guard item.origin == .omniFocus, item.isUnfinished, work.includes(item),
                  let remote = item.remoteID, ExistingTaskLink.isCurrent(remote, catalog: catalog) else { return false }
            if let allowed { return item.project.map { allowed.contains($0.id) } ?? false }
            return true
        }
        return try Self(items: visible, catalog: catalog)
    }
}

struct ProjectReviewButton: View {
    @ObservedObject var model: Workspace
    var folder: String?
    @UIState private var open = false
    var body: some View {
        Button("项目回顾与检查", systemImage: "checklist.checked") { open = true }
            .disabled(!model.omniEnabled || model.inProgress)
            .sheet(isPresented: $open) {
                ProjectReviewSheet(model: model, store: model.plans, sync: model.omniRefresh, folder: folder)
            }
    }
}

struct ProjectReviewSheet: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var sync: OmniRefreshController
    let folder: String?
    @Environment(\.dismiss) private var dismiss
    @UIState private var page: Page?
    @UIState private var failure: String?
    private struct Proposal: Identifiable {
        let change: ProjectChange
        let input: Input
        let label: String
        let permit: OmniAutomation.Permit
        var id: String { change.id }
    }
    @UIState private var proposal: Proposal?
    @UIState private var busy = false
    @UIState private var draft: OmniEditDraft?
    @UIState private var reminder: (FollowUpQueue.Row, Page)?
    @UIState private var filter: FollowUpQueue.Status?
    @UIState private var notice: String?
    @UIState private var material: (entry: Entry, input: Input)?
    @UIState private var editorPermit: OmniAutomation.Permit?
    @UIState private var incubation: PlanItem?
    @UIState private var clock = Date()
    enum Tab: String, CaseIterable { case review = "回顾", health = "项目检查", backlog = "积压任务", waiting = "等待回复" }
    @UIState private var tab = Tab.review
    enum Layout {
        static let width: CGFloat = 660, height: CGFloat = 520, visible = 4

    }
    struct Input: Equatable {
        let version: UUID
        let folder: String?
        let enabled: Bool
        let clock: Date
        let zone: TimeZone
        let rules: ActionRules
    }
    struct Page: Sendable {
        let input: Input
        let snapshot: ActionSnapshot
        let rows: [ProjectActivity]
        let origins: [String:AwaitJournal.Origin]
        let historyUnavailable: Bool
        let originals: [String:PlanItem]
        let checks: [ProjectActivity]
        let waiting: FollowUpQueue
        let ledger: FollowUpLedger?
        let backlog: [ActionSnapshot.Action]
        let labels: [String:String]
        let hierarchy: PlannerListHierarchy
    }
    var input: Input {
        .init(version: store.generation, folder: folder, enabled: model.omniEnabled, clock: clock, zone: .current, rules: model.planner.actions.values.rules)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text("项目回顾").font(.title2.bold())
                Spacer()
                Button("立即同步") { sync.startManual() }.disabled(!sync.canStartManual || busy)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            Picker("检查内容", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if let error = failure ?? sync.failure ?? model.planner.actions.problem { Text(error).foregroundStyle(.red) }
            if let page, page.input == input, input.enabled, store.issue == nil {
                let count = page.rows.prefix { ($0.project.nextReviewDate ?? .distantFuture) <= page.snapshot.now }.count
                if tab == .waiting {
                    HStack {
                        Picker("跟进状态", selection: $filter) {
                            Text("全部 · \(page.waiting.rows.count)").tag(FollowUpQueue.Status?.none)
                            ForEach(FollowUpQueue.Status.allCases, id: \.self) { status in
                                Text("\(status.label) · \(page.waiting.counts[status] ?? .zero)").tag(Optional(status))
                            }
                        }.fixedSize()
                        Spacer()
                        Button("刷新跟进") { clock = Date() }.disabled(busy)
                    }
                    if let notice { Text(notice).foregroundStyle(.secondary) }
                } else if tab == .review {
                    Text("到期 \(count) 项 · 含暂停项目 · 依据最近一次同步").foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                        switch tab {
                        case .review, .health:
                            let rows = tab == .review ? page.rows : page.checks
                            if rows.isEmpty { Text("当前范围没有需要检查的项目") }
                            ForEach(rows) { row in card(row, page) }
                        case .backlog: taskRows(page.backlog, page: page)
                        case .waiting:
                            ActionSettings(model: model, waiting: true)
                            if page.historyUnavailable { Text(AwaitJournal.Policy.unavailable.message).foregroundStyle(.red) }
                            if page.ledger == nil { Text(FollowUpLedger.Policy.unavailable.message).foregroundStyle(.red) }
                            let visible = page.waiting.visible(filter)
                            if visible.isEmpty { Text("当前范围暂无符合条件的等待任务") }
                            ForEach(visible) { row in taskRow(row.action, page: page, waiting: row) }
                        }
                    }
                }
            } else if failure == nil { ProgressView() }
            Spacer(minLength: .zero)
        }
        .padding().frame(width: Layout.width, height: Layout.height)
        .interactiveDismissDisabled(busy)
        .task(id: input) { await load(input) }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(ActionRules.Limits.tick)) } catch { return }
                if !busy && proposal == nil && draft == nil && material == nil && incubation == nil { clock = Date() }
            }
        }
        .confirmationDialog("在本机笔记中新建草稿？", isPresented: Binding(
            get: { incubation != nil }, set: { if !$0 { incubation = nil } }
        ), presenting: incubation) { item in
            Button("打开草稿") { incubate(item) }
        } message: { item in
            Text("将带入「\(item.title)」和 OmniFocus 链接。草稿仅在本机暂存，保存后可随知识库分享。")
        }
        .alert(item: $proposal) { captured in
            let change = captured.change
            if let exit = change.exit {
                return Alert(title: Text(change.title),
                    message: Text("将修改 OmniFocus 中的「\(captured.label)」。已核对 \(exit.dropped.count) 项已结束任务。操作后项目将移出回顾列表。"),
                    primaryButton: .destructive(Text(change.title)) { save(captured) }, secondaryButton: .cancel())
            }
            return Alert(title: Text(change.title), message: Text("将修改 OmniFocus 中的「\(captured.label)」\(change.interval.map { " · " + $0.label } ?? "")。"),
                  primaryButton: .default(Text("确认写入")) { save(captured) }, secondaryButton: .cancel())
        }
        .sheet(isPresented: Binding(get: { draft != nil }, set: { if !$0 { draft = nil } })) {
            if let draft {
                OmniTaskEditor(model: model, draft: draft, sequential: draft.reviewCreation != nil,
                               mode: draft.reviewCreation == nil ? nil : .create, creationCheck: { values in
                    guard editorPermit?.current == true, model.companionEnabled, store.generation == draft.version,
                          !sync.requiresRefresh, !model.inProgress else { throw OmniSafety.stale }
                    try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
                    if let creation = draft.reviewCreation {
                        try model.planner.actions.checkRevision()
                        try creation.validate(values)
                        guard (creation.waitingTag != nil) == (reminder != nil) else { throw OmniSafety.stale }
                    }
                    if let (row, source) = reminder {
                        guard let ledger = source.ledger, !ledger.progress(row.key).replied,
                              (ledger.log(row.key)?.events.count ?? .zero) < FollowUpLedger.Policy.maxEvents,
                              values.projectID == row.action.item.project?.id,
                              values.parentID == store.catalog?.parents[row.key.remote], !values.completed,
                              !values.tagIDs.contains(row.key.tag) else { throw OmniSafety.stale }
                        try ledger.checkRevision(home: model.files.home)
                        try validate(row, source: source, created: false)
                    }
                }) { result in
                    if let (row, source) = reminder, case .saved = result { record(.created, row, source) }
                    self.reminder = nil
                    self.draft = nil
                }
            }
        }
        .sheet(isPresented: Binding(get: { material != nil }, set: { if !$0 { material = nil } })) {
            if let material, material.input == input, page?.input == input {
                ReviewMaterialPreview(entry: material.entry, model: model)
            } else { Text(MaterialPolicy.unavailable).padding() }
        }
    }

    private func load(_ value: Input) async {
        guard value.enabled, let catalog = store.catalog, store.issue == nil else {
            page = nil
            failure = OmniWritePolicy.refresh.message
            return
        }
        let journal = model.awaitOperation.journal
        let home = model.files.home
        let documents = store.projectDocuments
        let items = store.items, prefs = store.preferences, dependencies = store.dependencies
        let task = Task.detached(priority: .userInitiated) {
            let snapshot = try ActionSnapshot(items: items, catalog: catalog, preferences: prefs,
                                              dependencies: dependencies, rules: value.rules, now: value.clock)
            let work = try prefs.workScope.resolve(catalog: catalog)
            var allowed: Set<String>?
            if let folder = value.folder {
                guard let ids = try OmniFolderIndex(catalog: catalog, work: work)
                    .projectIDs(in: folder) else { throw OmniFolderIndex.unavailable }
                allowed = ids
            }
            let hierarchy = try PlannerListHierarchy.projectReview(items: items, catalog: catalog,
                                                                    work: work, allowed: allowed)
            let rows = snapshot.reviewQueue(in: allowed).map { activity in
                var copy = activity
                var seen = Set<EntryKey>()
                copy.materials = ((documents[activity.id] ?? []) + activity.materials).filter { seen.insert($0).inserted }
                return copy
            }
            let ids = Set(rows.map(\.id))
            let names = try catalog.projectFacets().filter { ids.contains($0.id) }
            var grouped = [String:[String]]()
            for name in names { grouped[name.fullName, default: []].append(name.id) }
            var labels = [String:String]()
            for (name, ids) in grouped {
                for (index, id) in ids.enumerated() {
                    labels[id] = ids.count == 1 ? name : name + " · " + String(index + 1)
                }
            }
            let backlog = snapshot.ordered.compactMap { snapshot.actions[$0] }.filter { action in
                guard action.item.origin == .omniFocus, !snapshot.backlog(action).isEmpty else { return false }
                if let allowed { return action.item.project.map { allowed.contains($0.id) } ?? false }
                return true
            }
            // Existing waiting tasks without a receipt keep an unknown start.
            let history = try? journal.read()
            let origins = history?.origins ?? [:]
            let sources = Set(origins.values.map(\.source))
            var originals = [String:PlanItem]()
            for item in items where !item.missing {
                if let id = item.remoteID, sources.contains(id) { originals[id] = item }
            }
            let ledger = try? FollowUpLedger(home: home)
            let waiting = try FollowUpQueue(snapshot: snapshot, catalog: catalog, allowed: allowed, origins: origins) {
                ledger?.progress($0) ?? .init()
            }
            return Page(input: value, snapshot: snapshot, rows: rows, origins: origins,
                        historyUnavailable: history == nil, originals: originals,
                        checks: rows.filter { !snapshot.health($0).isEmpty },
                        waiting: waiting, ledger: ledger, backlog: backlog, labels: labels, hierarchy: hierarchy)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled, input == value else { return }
            page = result
            failure = nil
        } catch {
            if !Task.isCancelled && input == value { failure = error.localizedDescription }
        }
    }

    private func card(_ row: ProjectActivity, _ page: Page) -> some View {
        let p = row.project
        return GroupBox {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Text(verbatim: page.labels[p.id] ?? p.name).font(.headline)
                    if p.status == .onHold { Text("已暂停").foregroundStyle(.secondary) }
                    Spacer()
                    if let date = p.nextReviewDate {
                        Text(date <= page.snapshot.now ? "待回顾" : "下次回顾").font(.caption)
                        Text(date, style: .date).foregroundStyle(date <= page.snapshot.now ? Color.orange : Color.secondary)
                    } else { Text("回顾日期未知") }
                    Menu("结束项目") {
                        Button("完成项目…") { propose(p, .complete) }
                        Button("放弃项目…", role: .destructive) { propose(p, .drop) }
                    }.fixedSize().disabled(p.status != .active || p.repeating != false || p.revisionDate == nil || sync.requiresRefresh)
                        .help(ProjectExit.blocked.message)
                    Button("在 OmniFocus 打开") { open(p) }
                }
                Text("完成 \(row.finished)/\(row.total) · 逾期 \(row.overdue) · 上次 \(p.lastReviewDate?.formatted(date: .abbreviated, time: .omitted) ?? "未知") · \(p.reviewInterval?.label ?? "周期未知")")
                    .font(.callout).foregroundStyle(.secondary)
                let signals = page.snapshot.health(row)
                if !signals.isEmpty {
                    Text(signals.map(\.rawValue).joined(separator: PlanPolicy.separator)).foregroundStyle(.orange)
                }
                ForEach(row.available.prefix(Layout.visible), id: \.self) { id in
                    if let action = page.snapshot.actions[id] {
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            if let title = page.hierarchy.parentTitle(of: id) {
                                PlannerParentCaption(title: title)
                            }
                            Button(action.item.title) { edit(.edit(action.item)) }.buttonStyle(.link)
                        }
                    }
                }
                ForEach(row.materials.prefix(Layout.visible), id: \.self) { key in
                    if let entry = model.materialEntry(key) {
                        Button(entry.doc.title, systemImage: "doc") { material = (entry, page.input) }.buttonStyle(.link)
                    }
                }
                HStack {
                    Button("补充下一步") { edit(.create(project: row.id)) }.disabled(p.status != .active)
                    if let period = p.reviewInterval, p.revisionDate != nil {
                        ReviewIntervalMenu(value: period) { propose(p, .interval, $0) }
                    }
                    Button(p.status == .active ? "暂停" : "恢复") { propose(p, p.status == .active ? .pause : .resume) }
                        .disabled(p.revisionDate == nil)
                    Spacer()
                    if p.nativeReview == true && p.revisionDate != nil && p.nextReviewDate != nil && p.reviewInterval != nil {
                        Button("标记已回顾") { propose(p, .mark) }.buttonStyle(.borderedProminent)
                    } else { Text("请在 OmniFocus 标记回顾").font(.caption) }
                }.disabled(sync.requiresRefresh || busy)
            }.padding(MistLayout.gap)
        }.disabled(busy || model.inProgress)
    }

    @ViewBuilder private func taskRows(_ rows: [ActionSnapshot.Action], page: Page) -> some View {
        if rows.isEmpty { Text("当前范围暂无符合条件的任务") }
        ForEach(rows) { action in taskRow(action, page: page, waiting: nil) }
    }

    @ViewBuilder private func taskRow(_ action: ActionSnapshot.Action, page: Page, waiting: FollowUpQueue.Row?) -> some View {
        let item = action.item
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            if let title = page.hierarchy.parentTitle(of: item.id) {
                PlannerParentCaption(title: title)
            }
            HStack {
                Text(verbatim: item.title).font(.headline)
                Spacer()
                Button("查看与完成") { edit(.edit(item)) }
                OmniActionControl(model: model, item: item) { _ in }
                if let waiting {
                    Button("创建催办…") {
                        edit(.sibling(item), reminder: item.title)
                        if draft != nil { reminder = (waiting, page) }
                    }.disabled(waiting.status == .replied || page.ledger == nil)
                } else {
                    Button("孵化笔记…") { incubation = item }
                    Button("拆分子任务…") { edit(.child(item)) }
                }
            }
            Text(item.project.flatMap { page.labels[$0.id] } ?? "收件箱").font(.caption)
            if let waiting {
                if let ledger = page.ledger {
                    FollowUpControls(row: waiting, ledger: ledger, defaults: page.input.rules.followDays) {
                        record($0, waiting, page)
                    }.id(waiting.key.occurrence)
                }
                if let start = waiting.start, let origin = page.origins[waiting.key.remote] {
                    Text("等待开始 \(start.formatted(date: .abbreviated, time: .shortened))")
                    if let original = page.originals[origin.source], original.project?.id == item.project?.id {
                        Button("原任务 · \(original.title)") { edit(.edit(original)) }
                    }
                } else { Text("等待开始时间未知") }
            } else {
                Text(page.snapshot.backlog(action).map(\.rawValue).joined(separator: PlanPolicy.separator))
            }
            ForEach(item.documentKeys, id: \.self) { key in
                if let entry = model.materialEntry(key) { Button(entry.doc.title) { material = (entry, page.input) }.buttonStyle(.link) }
            }
        }.disabled(busy || sync.requiresRefresh)
        Divider()
    }

    private func incubate(_ item: PlanItem) {
        do {
            let stamp = MaterialReviewStamp(model, customer: nil)
            guard let page, page.input == input, stamp.ready, stamp.enabled, !busy,
                  model.presentingPlanner, model.canSwitchEditor,
                  let personal = model.writable.first(where: { $0.mode == .local }),
                  !stamp.blocked.contains(personal.id),
                  page.backlog.contains(where: { $0.item == item }),
                  let catalog = store.catalog, let remote = item.remoteID,
                  ExistingTaskLink.isCurrent(remote, catalog: catalog),
                  try store.preferences.workScope.resolve(catalog: catalog).includes(item)
            else { throw OmniSafety.stale }
            try stamp.checkAccess(model.files)
            try store.checkRevision(page.input.version)
            try model.planner.actions.checkRevision()
            let doc = try IncubationDraft.make(item)
            model.openEditor(personal.library, doc, [])
            guard model.editor(for: EntryKey(library: personal.id, document: doc.id)) != nil else { throw WritingPolicy.stale }
        } catch { failure = error.localizedDescription }
    }

    private func validate(_ row: FollowUpQueue.Row, source: Page, created: Bool) throws {
        guard model.companionEnabled, !sync.requiresRefresh, !model.inProgress, sync.reading == nil,
              source.input.rules == model.planner.actions.values.rules,
              created || source.input == input,
              let catalog = store.catalog, let item = store.items.first(where: { $0.id == row.key.task }),
              item.project?.id == row.action.item.project?.id,
              try FollowUpKey(item, rules: source.input.rules) == row.key,
              catalog.tagMeta?[row.key.tag]?.status == .onHold,
              ExistingTaskLink.isCurrent(row.key.remote, catalog: catalog) else { throw OmniSafety.stale }
        try store.checkRevision(store.generation)
        try model.planner.actions.checkRevision()
        try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
        let work = try store.preferences.workScope.resolve(catalog: catalog)
        guard work.includes(item) else { throw PlanWorkScope.unavailable }
        if let folder {
            let ids = try OmniFolderIndex(catalog: catalog, work: work).projectIDs(in: folder)
            guard let project = item.project, ids?.contains(project.id) == true else { throw OmniFolderIndex.unavailable }
        }
    }

    private func record(_ change: FollowUpLedger.Change, _ row: FollowUpQueue.Row, _ source: Page) {
        guard !busy else { return }
        let revision = store.generation, permit = sync.permit, now = Date()
        busy = true
        Task { @MainActor in
            defer { busy = false; clock = Date() }
            do {
                guard let ledger = source.ledger else { throw FollowUpLedger.Policy.unavailable }
                let pending = try await MaterialReviewPage.background {
                    try ledger.prepare(change, for: row.key, at: now)
                }
                try pending.publish(home: model.files.home) {
                    guard permit.current, revision == store.generation else { throw OmniSafety.stale }
                    try validate(row, source: source, created: change == .created)
                }
                notice = change == .created ? "已核实催办任务，跟进记录已更新。" : "已更新本机跟进记录。"
            } catch {
                notice = change == .created ? "催办任务已创建，历史未保存。请勿重复创建。" : error.localizedDescription
            }
        }
    }

    func edit(_ target: OmniEditTarget, reminder: String? = nil) {
        do {
            guard page?.input == input, input.enabled, !busy, !sync.requiresRefresh else { throw OmniSafety.stale }
            let creation: ReviewCreation?
            let scope: ExecutionScope?
            switch target {
            case .child(let source), .sibling(let source):
                let index = try OmniTarget.Index(store)
                let original = try index.target(source)
                let tag = reminder == nil ? nil : input.rules.waitingTag
                guard !original.group, reminder == nil || tag != nil else { throw OmniSafety.stale }
                creation = ReviewCreation(target: original, waitingTag: tag)
                scope = try ExecutionScope(index: index, customer: folder.map { OmniCustomerScope(folderID: $0) })
                guard scope?.allows(original.project) == true else { throw OmniAction.restricted }
            default:
                creation = nil
                scope = nil
            }
            var form = try OmniEditDraft(target: target, catalog: store.catalog, items: store.items, version: store.generation,
                                      work: store.preferences.workScope.resolve(catalog: store.catalog), execution: scope)
            form.reviewCreation = creation
            editorPermit = sync.permit
            if let reminder {
                form.values.planned = nil
                form.values.title = String(("跟进 " + reminder).prefix(PlanPolicy.maxTitle))
            }
            self.reminder = nil
            draft = form
        } catch { failure = error.localizedDescription }
    }

    func propose(_ p: OmniCatalog.Project, _ kind: ProjectChange.Kind, _ period: ProjectChange.Period? = nil) {
        do {
            guard let page, page.input == input, input.enabled, let catalog = store.catalog,
                  let label = page.labels[p.id] else { throw OmniSafety.stale }
            let path = try OmniSafety.ancestry(p.id, in: catalog, scope: store.preferences.workScope)
            let exit = kind.closing ? try ProjectExit(project: p, items: store.items, catalog: catalog) : nil
            let change = try ProjectChange(p, kind: kind, interval: period, folders: path, exit: exit)
            proposal = Proposal(change: change, input: input, label: label, permit: sync.permit)
        }
        catch { failure = error.localizedDescription }
    }

    private func save(_ proposal: Proposal) {
        guard !busy, proposal.permit.current, proposal.input == input, page?.input == input else { failure = OmniSafety.stale.message; return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await proposal.change.run(model: model, version: proposal.input.version, permit: proposal.permit) }
            catch { failure = error.localizedDescription }
        }
    }

    private func open(_ p: OmniCatalog.Project) {
        guard input.enabled, page?.input == input, TaskLinkPolicy.validID(p.id),
              let url = try? TaskLinkPolicy.remoteURL(p.id),
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID)
        else { failure = OmniSafety.stale.message; return }
        Task { @MainActor in
            do { _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) }
            catch { failure = OmniWritePolicy.unavailable.message }
        }
    }
}

extension OmniCatalog.ReviewInterval {
    var label: String {
        switch unit {
        case .days: "每 \(steps) 天"
        case .weeks: "每 \(steps) 周"
        case .months: "每 \(steps) 月"
        case .years: "每 \(steps) 年"
        }
    }
}

private struct ReviewIntervalMenu: View {
    typealias Period = OmniCatalog.ReviewInterval
    let value: Period
    let apply: (Period) -> Void
    @UIState private var open = false
    @UIState private var steps = Period.range.lowerBound
    @UIState private var unit = Period.Unit.weeks
    var body: some View {
        Button("调整周期…") { steps = value.steps; unit = value.unit; open = true }
            .popover(isPresented: $open) {
                VStack {
                    Stepper("每 \(steps)", value: $steps, in: Period.range)
                    Picker("单位", selection: $unit) {
                        ForEach([Period.Unit.days, .weeks, .months, .years], id: \.self) { item in
                            Text(Period(steps: steps, unit: item).label).tag(item)
                        }
                    }
                    Button("继续…") { open = false; apply(.init(steps: steps, unit: unit)) }
                }.padding()
            }
    }
}

private struct FollowUpControls: View {
    let row: FollowUpQueue.Row
    let ledger: FollowUpLedger
    let defaults: Int
    let save: (FollowUpLedger.Change) -> Void
    @UIState private var confirm = false
    var body: some View {
        let progress = ledger.progress(row.key)
        let events = ledger.log(row.key)?.events ?? []
        HStack {
            Text(row.status.label).bold().foregroundStyle(row.status == .overdue ? Color.orange : Color.secondary)
            if let next = row.next, !progress.replied { Text(next, style: .date) }
            Spacer()
            if progress.replied {
                Button("恢复跟进") { save(.resumed) }
            } else {
                Menu("\(progress.workdays ?? defaults) 个工作日") {
                    Button("跟随默认周期") { save(.interval(nil)) }
                    ForEach(ActionRules.Limits.follow, id: \.self) { days in
                        Button("\(days) 个工作日") { save(.interval(days)) }
                    }
                }.fixedSize()
                Button("记为已催办") { save(.contacted) }.help("只记录跟进时间，不会发送消息")
                Button("收到回复") { save(.replied) }.help("只更新本机记录，完成任务请选查看与完成")
            }
        }
        if !events.isEmpty {
            DisclosureGroup("本机跟进历史 · \(events.count)") {
                ForEach(events.indices.reversed(), id: \.self) { index in
                    let event = events[index]
                    HStack {
                        Text(event.date.formatted())
                        Text(event.kind.label)
                        if event.kind == .interval { Text(event.days.map { "\($0) 个工作日" } ?? "跟随默认") }
                        Spacer()
                    }.font(.caption)
                }
                Button("清除此项历史…", role: .destructive) { confirm = true }
                    .confirmationDialog("清除本次跟进记录并恢复默认周期？", isPresented: $confirm) {
                        Button("清除本机历史", role: .destructive) { save(.clear) }
                    }
            }
        }
    }
}

enum IncubationDraft {
    private static let prefix = "孵化 · "
    private static let outline = "\n\n## 预期结果\n\n\n## 待核实的问题\n\n\n## 下一步\n\n- [ ] "
    static func make(_ item: PlanItem) throws -> Document {
        guard item.origin == .omniFocus, !item.missing, item.status == .todo || item.status == .doing,
              let id = item.remoteID, !TaskLinkPolicy.isOccurrenceID(id) else { throw OmniSafety.stale }
        try PlanPolicy.check(item.title, "任务标题", limit: PlanPolicy.maxTitle)
        let url = try TaskLinkPolicy.remoteURL(id)
        let title = String((prefix + item.title).prefix(Policy.maxName)).clean
        return Document(title: title, body: "[在 OmniFocus 查看任务](\(url.absoluteString))" + outline)
    }
}

private struct ReviewMaterialPreview: View {
    let entry: Entry
    @ObservedObject var model: Workspace
    @UIState private var verified: MaterialReviewStamp?
    @UIState private var failed = false

    var body: some View {
        let stamp = MaterialReviewStamp(model, customer: nil)
        Group {
            if verified == stamp, !failed {
                MaterialPreview(entry: entry, quote: nil, canOpen: false, model: model)
            } else if failed { Text(MaterialPolicy.unavailable).padding() }
            else { ProgressView().padding() }
        }
        .task(id: stamp) {
            verified = nil
            failed = false
            do {
                guard stamp.ready, stamp.enabled, entry.mode != .example, !stamp.blocked.contains(entry.id.library),
                      let current = model.materialEntry(entry.id), CitationDocument(entry: entry).matches(current)
                else { throw OmniSafety.stale }
                let files = model.files
                let check = model.plans.reviewRevisionCheck()
                try await MaterialReviewPage.background {
                    try stamp.checkAccess(files)
                    try check()
                    try MaterialReviewSession.verifyDisk(entry)
                }
                try Task.checkCancellation()
                try stamp.checkAccess(files)
                verified = stamp
                try await stamp.monitorAccess(files)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
