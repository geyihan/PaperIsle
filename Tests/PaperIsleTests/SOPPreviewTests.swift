import Foundation
import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
enum SOPFixture {
    static let body = "# 交付\n- 复核\n  - 确认\n- 复核\n- [x] 完成"
    static let project = ActionFixture.facet.id

    // Opening a workspace also starts a filesystem monitor, an index and
    // recognition. Bound only that startup burst across independent suites.
    // Each operation, including its own write/cancellation races, remains free.
    private static let startupLimit = 3
    private static var starting = 0
    private static var waiting = [CheckedContinuation<Void, Never>]()

    private static func load(_ model: Workspace) async throws {
        if starting < startupLimit {
            starting += 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if waiting.isEmpty { starting -= 1 }
            else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        model.refresh()
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while model.inProgress || model.busySearching || model.indexStatus == .working || model.recognition.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.errorMessage == nil && model.omniEnabled)
    }

    static func run(_ operation: (Workspace, Entry) async throws -> Void) async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        let seed = try LibraryStore.create(at: files.myLibrary, name: "本机测试", hierarchical: true)
        let source = Document(title: "示例 SOP", body: body)
        let library = try LibraryStore.save(source, in: seed)
        let key = EntryKey(library: library.id, document: source.id)
        var state = LocalState(examples: false)
        var access = ExtensionPreferences()
        access.set(.omniFocus, enabled: true)
        state.extensions = access
        try state.save(to: files.settings)
        let store = PlanStore(home: home)
        try store.mergeSnapshot(OmniSnapshot(items: [], catalog: ActionFixture.catalog([])), links: [])
        let model = Workspace(files: files)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        try await load(model)
        let entry = try #require(model.materialEntry(key))
        try await operation(model, entry)
    }
}

@Suite("SOP 只读预览与范围边界")
@MainActor
struct SOPPreviewTests {
    @Test func explicitSelectionRequiresCompleteAncestryAndDistinctIDs() async throws {
        try await SOPFixture.run { model, entry in
            let version = model.plans.generation
            let view = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let nodes = view.outline.nodes
            try #require(nodes.count == 4)
            let ids = nodes.map(\.id)
            let project = [SOPFixture.project]
            let all = Set(ids)
            for invalid: Set<Int> in [[], [ids[0]], [ids[2]], [ids[0], ids[2]], [ids[0], ids[1], -1]] {
                #expect(throws: (any Error).self) { try view.selected(projectIDs: project, nodes: invalid) }
            }
            for invalid in [[], [""], ["removed"], project + project] {
                #expect(throws: (any Error).self) { try view.selected(projectIDs: invalid, nodes: all) }
            }
            let chosen = try view.selected(projectIDs: project, nodes: [ids[3], ids[0]])
            #expect(chosen.map(\.id) == [ids[0], ids[3]])
            #expect(try view.selected(projectIDs: project, nodes: all) == nodes)
            #expect(view.projects.labels[SOPFixture.project]?.contains(SOPFixture.project) == true)
            for scheme in [ColorScheme.light, .dark] {
                let sheet = SOPPreviewSheet(model: model, customer: nil, preview: view)
                let host = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.width == SOPPreviewSheet.UI.width)
                #expect(host.fittingSize.height == SOPPreviewSheet.UI.height)
            }
            #expect(model.plans.generation == version && model.plans.items.isEmpty)
            #expect(model.taskLinks.items.isEmpty && !model.omniWrites.busy && model.omniRefresh.reading == nil)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test func eligibleProjectsRespectDirectoryAndCustomerRestrictions() throws {
        let folders = [OmniCatalog.Folder(id: "f", name: "范围", parentID: nil)]
        let projects: [OmniCatalog.Project] = [
            .init(id: "a", name: "同名", folderID: "f", status: .active),
            .init(id: "b", name: "同名", folderID: "f", status: .active),
            .init(id: "c", name: "其他", folderID: nil, status: .active),
            .init(id: "d", name: "搁置", folderID: "f", status: .onHold),
            .init(id: "e", name: "未知", folderID: "f"),
            .init(id: "g", name: "结案", folderID: "f", status: .done)
        ]
        let directory = OmniCatalog(folders: folders, projects: projects, taskIDs: [], parents: [:],
                                    tags: [], plannedDates: [:], displayOnly: [])
        func choices(_ work: PlanWorkScope, _ customer: OmniCustomerScope?) throws -> SOPProjects {
            try SOPProjects(items: [], catalog: directory, work: work, customer: customer)
        }
        let scope = PlanWorkScope(excludedProjects: ["b"])
        let customer = OmniCustomerScope(folderID: "f")
        let full = try SOPProjects(items: Array(repeating: PlanItem(title: "容量"), count: PlanPolicy.maxItems),
                                   catalog: directory, work: scope, customer: customer, inspecting: true)
        #expect(full.options.map(\.id) == ["a"] && full.capacity == .zero)
        let legacy = OmniCatalog(folders: folders, projects: projects, taskIDs: [], parents: [:])
        let readOnly = try SOPProjects(items: [], catalog: legacy, work: scope, customer: customer, inspecting: true)
        #expect(!readOnly.writable && readOnly.capacity == .zero)
        #expect(throws: (any Error).self) {
            try SOPProjects(items: [], catalog: legacy, work: scope, customer: customer)
        }
        let allowed = try choices(scope, customer)
        #expect(allowed.options.map(\.id) == ["a"])
        #expect(allowed.labels.count == 1 && allowed.labels["a"]?.hasSuffix("a") == true)
        #expect(throws: (any Error).self) { try choices(scope, .init(folderID: "f", projectID: "b")) }
        #expect(throws: (any Error).self) { try choices(scope, .init(folderID: "f", projectID: "c")) }
        #expect(throws: (any Error).self) { try choices(scope, .init(folderID: "missing")) }
        #expect(throws: (any Error).self) { try choices(scope, .init(folderID: "f", tagID: "tag")) }
        #expect(throws: (any Error).self) { try choices(.init(includedFolders: ["missing"]), nil) }
        #expect(throws: (any Error).self) {
            try SOPProjects(items: Array(repeating: PlanItem(title: "容量"), count: PlanPolicy.maxItems),
                            catalog: directory, work: scope, customer: nil)
        }
    }

    @Test func staleAuthorityPlanUnsavedEditorAndCancellationStopBeforeHandoff() async throws {
        try await SOPFixture.run { model, entry in
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            await #expect(throws: (any Error).self) { try await SOPPreview.prepare(entry, in: model, customer: nil) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            #expect(throws: (any Error).self) { try preview.check(model) }
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            try model.plans.save(PlanItem(title: "本机新增"), replacing: nil)
            #expect(throws: (any Error).self) { try fresh.check(model) }
            let cancelled = Task { @MainActor in try await SOPPreview.prepare(entry, in: model, customer: nil) }
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            let tab = EditorSession(library: entry.library, document: entry.doc, files: [])
            tab.input.body = "尚未保存的编辑"
            model.tabState.open(tab)
            await #expect(throws: (any Error).self) { try await SOPPreview.prepare(entry, in: model, customer: nil) }
            #expect(model.plans.items.count == 1 && model.taskLinks.items.isEmpty)
        }
    }

    @Test func diskReplacementAndMismatchedEntryCannotBePreviewed() async throws {
        try await SOPFixture.run { model, entry in
            var changed = entry.doc
            changed.body += "\n- 新步骤"
            let forged = Entry(library: entry.library, mode: .local, doc: changed)
            await #expect(throws: (any Error).self) { try await SOPPreview.prepare(forged, in: model, customer: nil) }
            let result = try LibraryStore.save(changed, in: entry.library)
            await #expect(throws: (any Error).self) { try await SOPPreview.prepare(entry, in: model, customer: nil) }
            #expect(try LibraryStore.load(at: result.root).revision == result.revision)
            #expect(model.plans.items.isEmpty)
        }
    }
}
