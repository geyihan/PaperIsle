import AppKit
import SwiftUI
import IsleCore
import OSLog

enum OmniPerspectiveUI {
    static let title = "自定义透视"
    static let action = title + "…"
    static let icon = "rectangle.3.group"
    static let width: CGFloat = 560
    static let height: CGFloat = 450
    static let query = "按名称或标识搜索"
    static let help = "先在 OmniFocus 打开所选透视，再核对当前窗口任务。不会修改任务。"
    static let detail = "可在 OmniFocus 中选择任务，再用「在纸屿中查看」打开关联资料。"
    static let leave = "切换成功后关闭计划中心，以接收伴侣链接"
    static let kept = "已切换透视。请先结束计划中心的操作，再使用伴侣。"
    static let noEntries = "上次同步没有自定义透视"
    static let noMatches = "没有匹配的透视"
    static let changed = "同步状态或授权已变化，请关闭后重新打开。"
    static let ready = "已切换透视。"
    static let background = "已切换透视，请在 OmniFocus 查看。"
    static let host = "在 OmniFocus 打开"
    static let manage = "管理透视"
    static let visible = "可见"
    static let hidden = "已隐藏"
    static let hide = "隐藏"
    static let show = "恢复显示"
    static let pin = "收藏"
    static let unpin = "取消收藏"
    static let earlier = "收藏上移"
    static let later = "收藏下移"
}

struct OmniPerspectiveSheet: View {
    private typealias UI = OmniPerspectiveUI
    private typealias Directory = OmniPerspectiveDirectory
    private struct Filter: Equatable, Sendable {
        let revision: UUID
        let query: String
        let hidden: Bool
    }
    @UIState private var result: (filter: Filter, rows: [Directory.Row])?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @UIState private var version: UUID
    @UIState private var permit: OmniAutomation.Permit
    @UIState private var directory: Directory?
    @UIState private var query = ""
    @UIState private var hidden = false
    @UIState private var issue: String?
    @UIState private var message: String?
    @UIState private var expired = false
    @UIState private var switching: Task<Void, Never>?
    @UIState private var leavePlanner = false
    private let customer: OmniCustomerScope?
    private let finishPlan: (@MainActor () -> Bool)?

    init(model: Workspace, customer: OmniCustomerScope? = nil, finishPlan: (@MainActor () -> Bool)? = nil) {
        self.customer = customer
        self.finishPlan = finishPlan
        self.model = model
        store = model.plans
        sync = model.omniRefresh
        writes = model.omniWrites
        _version = UIState(initialValue: model.plans.generation)
        _permit = UIState(initialValue: model.omniRefresh.permit)
    }

    private var valid: Bool {
        !expired && permit.current && model.companionEnabled && !model.inProgress &&
            store.issue == nil && store.generation == version && !writes.busy &&
            !sync.requiresRefresh && sync.reading == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Label(UI.title, systemImage: UI.icon).font(.title2.bold())
            Text(UI.help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !valid {
                Text(UI.changed)
            } else if let directory {
                controls(directory)
                if let warning = directory.issue { Text(warning).foregroundStyle(.orange) }
                list(directory)
                if finishPlan != nil {
                    Toggle(UI.leave, isOn: $leavePlanner).disabled(switching != nil)
                }
            } else if issue == nil {
                ProgressView()
            }
            Spacer(minLength: .zero)
            if valid, let issue { Text(issue).foregroundStyle(.red) }
            Divider()
            HStack {
                if switching != nil { ProgressView().controlSize(.small) }
                Text(valid ? message ?? UI.detail : UI.detail).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { switching?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: UI.width, height: UI.height)
        .task(id: valid) { await load() }
        .task(id: valid) {
            guard valid else { return }
            do { try await MaterialReviewStamp(model, customer: nil).monitorAccess(model.files) }
            catch { if !Task.isCancelled { invalidate() } }
        }
        .onDisappear { switching?.cancel() }
    }

    private func controls(_ index: Directory) -> some View {
        HStack {
            TextField(UI.query, text: $query)
                .onChange(of: query) { _, value in
                    if value.count > Policy.maxQuery { query = String(value.prefix(Policy.maxQuery)) }
                }
            Picker(UI.title, selection: $hidden) {
                Text(UI.visible + " \(index.count - index.hiddenCount)").tag(false)
                Text(UI.hidden + " \(index.hiddenCount)").tag(true)
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }.disabled(switching != nil)
    }

    private func list(_ index: Directory) -> some View {
        let filter = Filter(revision: index.revision, query: query, hidden: hidden)
        return VStack(alignment: .leading) {
            if let result, result.filter == filter {
                entries(result.rows, index: index)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: filter) {
            let work = Task.detached(priority: .userInitiated) {
                index.rows(query: filter.query, hidden: filter.hidden)
            }
            let rows = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, valid, directory?.revision == filter.revision,
                  query == filter.query, hidden == filter.hidden else { return }
            result = (filter, rows)
        }
    }

    @ViewBuilder private func entries(_ rows: [Directory.Row], index: Directory) -> some View {
        if rows.isEmpty {
            Text(index.count == 0 ? UI.noEntries : UI.noMatches).foregroundStyle(.secondary)
        } else {
            List(rows) { row in
                HStack {
                    if index.pinPositions[row.id] != nil {
                        Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel(UI.pin)
                    }
                    VStack(alignment: .leading) {
                        Text(verbatim: row.name).lineLimit(1).help(row.name)
                        if index.duplicate(row) {
                            Text(verbatim: row.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(row.id)
                        }
                    }
                    Spacer()
                    if hidden {
                        Button(UI.show) { change(row, .show) }.disabled(index.issue != nil)
                    } else {
                        WindowTaskButton(model: model, perspective: row, customer: customer)
                        Button(UI.host) { open(row) }
                        Menu {
                            if let position = index.pinPositions[row.id] {
                                Button(UI.unpin) { change(row, .unpin) }
                                Button(UI.earlier) { change(row, .earlier) }.disabled(position == index.pins.startIndex)
                                Button(UI.later) { change(row, .later) }.disabled(position + 1 == index.pins.endIndex)
                            } else {
                                Button(UI.pin) { change(row, .pin) }
                            }
                            Divider()
                            Button(UI.hide) { change(row, .hide) }
                        } label: { Image(systemName: "ellipsis.circle").accessibilityLabel(UI.manage) }
                        .menuStyle(.borderlessButton).fixedSize().disabled(index.issue != nil)
                    }
                }.buttonStyle(.borderless)
            }.disabled(switching != nil)
        }
    }

    private func invalidate() {
        expired = true
        directory = nil
        result = nil
        switching?.cancel()
    }

    private func verify() throws {
        guard valid else { throw PlanArchivePolicy.stale }
        try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
        try store.checkRevision(version)
    }

    private func load() async {
        guard valid else { invalidate(); return }
        let home = model.files.home, catalog = store.catalog
        let worker = Task.detached(priority: .userInitiated) {
            try Directory(catalog: catalog, home: home)
        }
        do {
            let loaded = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            try verify()
            directory = loaded
            try await store.monitorRevision(version)
        } catch {
            guard !Task.isCancelled else { return }
            if directory == nil { issue = OmniPerspectivePolicy.unsupported.message }
            else { invalidate() }
        }
    }

    private func change(_ row: Directory.Row, _ request: Directory.Change) {
        guard switching == nil, var updated = directory else { return }
        do { try verify() } catch { invalidate(); return }
        do {
            try updated.update(row, request)
            directory = updated
            issue = nil
            message = nil
        } catch {
            issue = (error as? Problem)?.message ?? OmniPerspectivePolicy.unavailable.message
        }
    }

    private func open(_ row: Directory.Row) {
        guard switching == nil, valid, !hidden else { return }
        issue = nil
        message = nil
        switching = Task { @MainActor in
            defer { switching = nil }
            do {
                let candidate = try Self.hostURL()
                let host = try await Task.detached(priority: .userInitiated) {
                    try OmniActionPlugin.validateHost(candidate)
                }.value
                try Task.checkCancellation()
                guard try Self.hostURL() == host else { throw OmniPerspectivePolicy.failed }
                try await OmniPerspectiveBridge.open(row, catalog: store.catalog, permit: permit, verify: verify)
                guard valid, !Task.isCancelled else { return }
                let apps = NSRunningApplication.runningApplications(withBundleIdentifier: OmniFocusScript.bundleID)
                guard apps.count == 1, let app = apps.first, app.bundleURL == host,
                      app.isActive || app.activate(options: []) else {
                    message = UI.background
                    return
                }
                let deadline = ContinuousClock.now.advanced(by: OmniPerspectivePolicy.activationTimeout)
                while !app.isActive && !app.isTerminated && ContinuousClock.now < deadline {
                    try await Task.sleep(for: OmniPerspectivePolicy.activationInterval)
                }
                try Task.checkCancellation()
                guard app.isActive, !app.isTerminated, try Self.hostURL() == host else {
                    message = UI.background
                    return
                }
                if let finishPlan {
                    if leavePlanner { try verify() }
                    if !leavePlanner || !finishPlan() { message = UI.kept }
                } else {
                    message = UI.ready
                }
            } catch {
                guard !Task.isCancelled else { return }
                issue = OmniPerspectivePolicy.failed.message
                OmniPerspectivePolicy.log.warning("Host perspective change unconfirmed")
            }
        }
    }

    private static func hostURL() throws -> URL {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: OmniFocusScript.bundleID)
        if apps.isEmpty, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID) {
            return app
        }
        guard apps.count == 1, let app = apps.first, !app.isTerminated,
              let url = app.bundleURL else { throw OmniPerspectivePolicy.failed }
        return url
    }
}
