import Foundation
import SwiftUI
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 伴侣只读定位", .serialized)
struct OmniCompanionTests {
    typealias Route = OmniCompanionRoute

    @Test func canonicalAddressRoundTripsWithoutContent() throws {
        for id in ["A", "aZ91_123-x", String(repeating: "a", count: TaskLinkPolicy.maxID)] {
            let route = try #require(Route(taskID: id))
            #expect(route.address == "paperisle://omnifocus/task/" + id)
            let url = try #require(URL(string: route.address))
            #expect(Route(url) == route)
            #expect(ReadingDestination(url) == .companion(route))
            #expect(Route(url)?.taskID == id)
            #expect(TaskBacklink.parse(url) == nil)
            #expect(Desktop.destination(url) == nil)
        }
        #expect(Route(taskID: "taskA") != Route(taskID: "taska"))
    }

    @Test func bundledCompanionUsesNativeRoutePolicy() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let info = try Data(contentsOf: root.appending(path: "Config/Info.plist"))
        let dictionary = try #require(PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any])
        let manifest = try #require(dictionary[OmniActionKind.companion.rawValue] as? [String: String])
        let name = try #require(manifest["file"])
        try #require(!name.contains("/") && name.hasSuffix(".omnifocusjs"))
        let script = try String(contentsOf: root.appending(path: "Resources").appending(component: name), encoding: .utf8)
        #expect(script.contains("prefix: \"\(Route.prefix)\""))
        #expect(script.contains("selectionPrefix: \"\(Route.selectionPrefix)\""))
        #expect(script.contains("projectPrefix: \"\(Route.projectPrefix)\""))
        #expect(script.contains("const limit = \(Route.maxSelection)\n"))
        #expect(script.contains("separator: \"\(Route.separator)\""))
        #expect(script.contains("maxID: \(TaskLinkPolicy.maxID),"))
    }

    @Test func identifiersExcludeHistoryAndEncodedDelimiters() {
        for bad in ["", "a.1", "a.001", ".", "..", "a/b", " x", "a\nb", "a\u{0}b", "任务", "a:b",
                    "@b", "a#b", "a?b", "%2F", "%61", "a\\b", "a\u{200B}", "a&b", "a=b",
                    String(repeating: "a", count: TaskLinkPolicy.maxID + 1)] {
            #expect(Route(taskID: bad) == nil)
            if let url = URL(string: Route.prefix + bad) { #expect(Route(url) == nil) }
        }
    }

    @Test func denyNoncanonicalRoutesAndCommands() throws {
        let root = "paperisle://omnifocus"
        let canonical = Route.prefix + "Abc_0"
        for raw in [Route.prefix, canonical + "/", canonical + "/complete", canonical + "?",
                    canonical + "#", canonical + "?complete=1", canonical + "#fragment",
                    canonical + "?x-success=other%3A%2F%2Fhost", root + "/task/../task/a",
                    root + "//task/a", root + "/task/%41", root + "/task/a%252Fb",
                    root + "/task/a%0A", root + "/task/%00", root + "/task//A",
                    root + "/plan/a", root + "/create/a", root + "/task/omnifocus:///task/a",
                    "paperisle://u:p@omnifocus/task/a", "paperisle://omnifocus:80/task/a",
                    "paperisle://omnifocus.example/task/a", "https://omnifocus/task/a",
                    "paperisle://task/a", "paperisle://omnifocus/task/" + String(repeating: "a", count: Route.maxBytes)] {
            let url = try #require(URL(string: raw))
            #expect(Route(url) == nil)
        }
        let base = try #require(URL(string: Route.prefix))
        let relative = try #require(URL(string: "a", relativeTo: base))
        #expect(Route(relative) == nil)
    }
}

extension OmniCompanionTests {
    @Test func maximumSnapshotLocatesOnlyOneCurrentTaskAndRejectsOverflow() throws {
        let remote = (0..<PlanPolicy.maxRemote).map { ActionFixture.item("source_\($0)") }
        let localCount = PlanPolicy.maxItems - remote.count
        var items = (0..<localCount).map { PlanItem(title: "本机任务 \($0)") } + remote
        let task = try #require(remote.last)
        let id = try #require(task.remoteID)
        let catalog = ActionFixture.catalog(remote)
        let version = UUID()
        let request = OmniCompanionRequest(route: try #require(Route(taskID: id)), version: version)
        func resolve() throws -> OmniCompanionRequest.Preview {
            try request.resolve(enabled: true, version: version, items: items,
                                catalog: catalog, preferences: .init(), expected: task)
        }
        let preview = try resolve()
        #expect(preview.task == task.id && preview.occurrence == task.reviewIdentity)
        items.append(PlanItem(title: "超过上限"))
        #expect(throws: (any Error).self) { try resolve() }
        items.removeLast()
        try #require(localCount > 0)
        items[0].reviewID = task.reviewIdentity
        #expect(throws: (any Error).self) { try resolve() }
    }

    @Test func previewRequiresCurrentAuthorizedSnapshot() throws {
        var task = ActionFixture.item("Target")
        task.note = "不能导出的备注"
        let version = UUID()
        let request = OmniCompanionRequest(route: try #require(Route(taskID: "Target")), version: version)
        let catalog = ActionFixture.catalog([task])
        func preview(_ rows: [PlanItem], _ directory: OmniCatalog?, enabled: Bool = true,
                     generation: UUID? = nil, prefs: PlanPreferences = .init()) throws -> OmniCompanionRequest.Preview {
            try request.resolve(enabled: enabled, version: generation ?? version, items: rows,
                                catalog: directory, preferences: prefs)
        }
        let result = try preview([task], catalog)
        #expect(result.task == task.id && result.title == task.title && result.occurrence == task.reviewIdentity)
        #expect(!String(describing: result).contains(task.note))
        #expect(throws: (any Error).self) { try preview([task], catalog, enabled: false) }
        #expect(throws: (any Error).self) { try preview([task], catalog, generation: UUID()) }
        #expect(throws: (any Error).self) { try preview([task], nil) }
        #expect(throws: (any Error).self) { try preview([task, task], catalog) }
        var restricted = PlanPreferences()
        restricted.workScope = .init(excludedProjects: [ActionFixture.facet.id])
        #expect(throws: (any Error).self) { try preview([task], catalog, prefs: restricted) }
        restricted.workScope = .init(includedFolders: ["missing"])
        #expect(throws: (any Error).self) { try preview([task], catalog, prefs: restricted) }
        var old = catalog
        old.completionStates = nil
        #expect(throws: (any Error).self) { try preview([task], old) }
        var history = catalog
        history.completionStates?["Target"] = .init(repeating: false, past: true, modified: nil)
        #expect(throws: (any Error).self) { try preview([task], history) }
        task.missing = true
        #expect(throws: (any Error).self) { try preview([task], catalog) }
    }

    @MainActor @Test func coldStartAndRevocationUseTemporaryArchiveOnly() async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        var local = LocalState(examples: false)
        var prefs = ExtensionPreferences()
        prefs.set(.omniFocus, enabled: true)
        #expect(!prefs.background && prefs.refresh == .manual)
        local.extensions = prefs
        try local.save(to: files.settings)
        let tasks = ["Target", "Other"].map(ActionFixture.item)
        let rows = tasks.map { OmniPlanRecord(id: $0.title, title: $0.title, project: $0.project, tags: [],
                                                planned: nil, due: nil, completed: nil, status: .open) }
        let store = PlanStore(home: home)
        var catalog = ActionFixture.catalog(tasks, parents: ["Other": "Target"])
        catalog.capabilities = OmniCapabilities(perspectives: true)
        catalog.perspectives = [.init(id: "custom", name: "本周交付")]
        try store.mergeSnapshot(.init(items: rows, catalog: catalog), links: [])
        let before = store.items
        let model = Workspace(files: files)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        let link = try #require(URL(string: Route.prefix + "Target"))
        model.openURL(link)
        model.openURL(try #require(URL(string: Route.prefix + "Different")))
        let timeout = ContinuousClock.now.advanced(by: .seconds(10))
        while model.inProgress || model.panel == nil || model.busySearching || model.indexStatus == .working {
            try #require(ContinuousClock.now < timeout)
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .companion(let request) = model.panel else { Issue.record("任务定位未打开"); return }
        #expect(request.route.taskID == "Target")
        #expect(model.planner.blocked(panel: model.panel, inProgress: false))
        #expect(model.plans.items == before && model.companionEnabled)
        #expect(model.omniRefresh.reading == nil && !model.omniWrites.busy)
        for scheme in [ColorScheme.light, .dark] {
            let sheet = OmniCompanionSheet(model: model, request: request)
            let view = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme))
            view.layoutSubtreeIfNeeded()
            await Task.yield()
            #expect(view.fittingSize.width > 0 && view.fittingSize.width <= Desktop.sheetWidth)
            let perspectives = OmniPerspectiveSheet(model: model)
            let panel = NSHostingView(rootView: perspectives.environment(\.colorScheme, scheme))
            panel.layoutSubtreeIfNeeded()
            await Task.yield()
            #expect(panel.fittingSize.width == OmniPerspectiveUI.width && panel.fittingSize.height == OmniPerspectiveUI.height)
        }
        #expect(!PlanCenter.finishForCompanion(in: model, dialog: .perspectives, pending: false))
        model.panel = .planner(nil)
        #expect(!PlanCenter.finishForCompanion(in: model, dialog: .syncDetails, pending: false))
        #expect(!PlanCenter.finishForCompanion(in: model, dialog: .perspectives, pending: true))
        model.openURL(link)
        guard case .planner = model.panel else { Issue.record("外部链接不能关闭计划中心"); return }
        #expect(PlanCenter.finishForCompanion(in: model, dialog: .perspectives, pending: false))
        #expect(model.panel == nil)
        for (address, names) in [(Route.selectionPrefix + "Other,Target", ["Other", "Target"]),
                                 (Route.projectPrefix + ActionFixture.facet.id, ["Target", "Other"])] {
            model.panel = nil
            model.openURL(try #require(URL(string: address)))
            guard case .companion(let next) = model.panel else { Issue.record("未打开伴侣预览"); return }
            let previews = try await next.localSelection(store: model.plans, enabled: model.companionEnabled)
            #expect(previews.rows.map(\.title) == names)
            #expect(model.omniRefresh.reading == nil && !model.omniWrites.busy)
        }
        try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
        model.panel = nil
        model.openURL(link)
        #expect(!model.companionEnabled && model.panel == nil)
        #expect(PlanStore(home: home).items == before)
        #expect(model.omniRefresh.reading == nil && !model.omniWrites.busy)
    }
}

extension OmniCompanionTests {
    @MainActor @Test func shortcutCopiesOnlyVerifiedCurrentTaskWithoutChangingPlan() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let key = "ABC_124-z"
        let task = ActionFixture.item(key)
        let record = OmniPlanRecord(id: key, title: "不公开的标题", project: task.project, tags: [],
                                    planned: nil, due: nil, completed: nil, status: .open)
        try store.mergeSnapshot(.init(items: [record], catalog: ActionFixture.catalog([task])), links: [])
        let version = store.generation
        let item = try #require(store.items.first)
        var writes: [String] = []
        func copy(_ row: PlanItem, _ generation: UUID, access: () -> Bool = { true }) async throws {
            try await OmniShortcut.copy(item: row, version: generation, store: store, authorized: access) { value in
                writes.append(value)
                return true
            }
        }
        try await copy(item, version)
        #expect(writes == [Route.prefix + key])
        let text = try #require(writes.first)
        let address = try #require(URL(string: text))
        let route = try #require(Route(taskID: key))
        #expect(ReadingDestination(address) == .companion(route))
        #expect(store.generation == version && PlanStore(home: home).items == [item])

        var changed = item
        changed.reviewID = UUID()
        await #expect(throws: (any Error).self) { try await copy(changed, version) }
        await #expect(throws: (any Error).self) { try await copy(item, UUID()) }
        await #expect(throws: (any Error).self) { try await copy(item, version) { false } }
        var checks = 0
        await #expect(throws: (any Error).self) {
            try await copy(item, version) {
                checks += 1
                return checks == 1
            }
        }
        #expect(checks == 2)
        do {
            try await OmniShortcut.copy(item: item, version: version, store: store, authorized: { true },
                                        write: { _ in false })
            Issue.record("剪贴板拒绝写入应失败")
        } catch let problem as Problem {
            #expect(problem.message == OmniShortcut.failed)
        }
        let cancelled = Task { @MainActor in try await copy(item, version) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        var prefs = store.preferences
        prefs.workScope = .init(excludedProjects: [ActionFixture.facet.id])
        let other = PlanStore(home: home)
        try other.configure(prefs)
        await #expect(throws: (any Error).self) { try await copy(item, version) }
        await #expect(throws: (any Error).self) {
            try await OmniShortcut.copy(item: item, version: other.generation, store: other, authorized: { true }) {
                writes.append($0)
                return true
            }
        }
        #expect(writes == [Route.prefix + key])
    }
}
