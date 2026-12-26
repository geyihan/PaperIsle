import SwiftUI
import IsleCore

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
    @UIState private var material: EntryKey?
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
        let waiting: [ActionSnapshot.Action]
        let backlog: [ActionSnapshot.Action]
        let labels: [String:String]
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
                Text("到期 \(count) 项 · 含暂停项目 · 依据最近一次同步").foregroundStyle(.secondary)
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
                            taskRows(page.waiting, page: page)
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
                if !busy && proposal == nil && draft == nil && material == nil { clock = Date() }
            }
        }
        .alert(item: $proposal) { captured in
            let change = captured.change
            return Alert(title: Text(change.title), message: Text("将修改 OmniFocus 中的「\(captured.label)」\(change.interval.map { " · " + $0.label } ?? "")。"),
                  primaryButton: .default(Text("确认写入")) { save(captured) }, secondaryButton: .cancel())
        }
        .sheet(isPresented: Binding(get: { draft != nil }, set: { if !$0 { draft = nil } })) {
            if let draft { OmniTaskEditor(model: model, draft: draft) { _ in self.draft = nil } }
        }
        .sheet(isPresented: Binding(get: { material != nil }, set: { if !$0 { material = nil } })) {
            if let key = material, let entry = model.materialEntry(key), page?.input == input {
                MaterialPreview(entry: entry, quote: nil, canOpen: false, model: model)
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
        let documents = store.projectDocuments
        let items = store.items, prefs = store.preferences, dependencies = store.dependencies
        let task = Task.detached(priority: .userInitiated) {
            let snapshot = try ActionSnapshot(items: items, catalog: catalog, preferences: prefs,
                                              dependencies: dependencies, rules: value.rules, now: value.clock)
            var allowed: Set<String>?
            if let folder = value.folder {
                guard let ids = try OmniFolderIndex(catalog: catalog, work: prefs.workScope.resolve(catalog: catalog))
                    .projectIDs(in: folder) else { throw OmniFolderIndex.unavailable }
                allowed = Set(ids)
            }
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
            let waiting = snapshot.followUps(allowed: allowed).sorted {
                let left = $0.item.remoteID.flatMap { origins[$0]?.started } ?? .distantFuture
                let right = $1.item.remoteID.flatMap { origins[$0]?.started } ?? .distantFuture
                return left < right
            }
            return Page(input: value, snapshot: snapshot, rows: rows, origins: origins,
                        historyUnavailable: history == nil, originals: originals,
                        checks: rows.filter { !snapshot.health($0).isEmpty },
                        waiting: waiting, backlog: backlog, labels: labels)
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
                        Button(action.item.title) { edit(.edit(action.item)) }.buttonStyle(.link)
                    }
                }
                ForEach(row.materials.prefix(Layout.visible), id: \.self) { key in
                    if let entry = model.materialEntry(key) {
                        Button(entry.doc.title, systemImage: "doc") { material = key }.buttonStyle(.link)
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
        ForEach(rows) { action in
            let item = action.item
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Text(verbatim: item.title).font(.headline)
                    Spacer()
                    Button("查看与完成") { edit(.edit(item)) }
                    OmniActionControl(model: model, item: item) { _ in }
                    if action.state == .waiting {
                        Button("创建催办…") { edit(.sibling(item), reminder: item.title) }
                    } else {
                        Button("拆分子任务…") { edit(.child(item)) }
                    }
                }
                Text(item.project.flatMap { page.labels[$0.id] } ?? "收件箱").font(.caption)
                if action.state == .waiting {
                    Text("跟进日期 \(action.deferDate?.formatted(date: .abbreviated, time: .omitted) ?? "未设定")")
                    if let origin = item.remoteID.flatMap({ page.origins[$0] }) {
                        Text("等待开始 \(origin.started.formatted(date: .abbreviated, time: .shortened))")
                        if let original = page.originals[origin.source], original.project?.id == item.project?.id {
                            Button("原任务 · \(original.title)") { edit(.edit(original)) }
                        }
                    } else { Text("等待开始时间未知") }
                } else {
                    Text(page.snapshot.backlog(action).map(\.rawValue).joined(separator: PlanPolicy.separator))
                }
                ForEach(item.documentKeys, id: \.self) { key in
                    if let entry = model.materialEntry(key) { Button(entry.doc.title) { material = key }.buttonStyle(.link) }
                }
            }.disabled(busy || sync.requiresRefresh)
            Divider()
        }
    }

    func edit(_ target: OmniEditTarget, reminder: String? = nil) {
        do {
            guard page?.input == input, input.enabled, !busy, !sync.requiresRefresh else { throw OmniSafety.stale }
            var form = try OmniEditDraft(target: target, catalog: store.catalog, items: store.items, version: store.generation,
                                      work: store.preferences.workScope.resolve(catalog: store.catalog))
            if let reminder {
                form.values.planned = nil
                form.values.title = String(("跟进 " + reminder).prefix(PlanPolicy.maxTitle))
            }
            draft = form
        } catch { failure = error.localizedDescription }
    }

    func propose(_ p: OmniCatalog.Project, _ kind: ProjectChange.Kind, _ period: ProjectChange.Period? = nil) {
        do {
            guard let page, page.input == input, input.enabled, let catalog = store.catalog,
                  let label = page.labels[p.id] else { throw OmniSafety.stale }
            let path = try OmniSafety.ancestry(p.id, in: catalog, scope: store.preferences.workScope)
            let change = try ProjectChange(p, kind: kind, interval: period, folders: path)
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
