import Foundation
import IsleCore
import IsleStorage
import OSLog

/// An ephemeral binding to one saved document. Never store a path, title or
/// body in a recovery record. Revision and task checks precede all handoffs.
struct SOPSource: Sendable {
    let key: EntryKey
    let mount: Mount
    let revision: UUID
    let modified: Date
    let title: String
    let body: String

    init(_ entry: Entry) throws {
        try MarkdownPolicy.validate(entry.doc.body)
        guard !entry.doc.body.clean.isEmpty, entry.library.root.isFileURL,
              entry.library.pendingIdentities[entry.doc.id] == nil else { throw ExistingTaskLink.staleDocument }
        key = entry.id
        mount = Shelf(library: entry.library, mode: entry.mode).mount
        revision = entry.library.revision
        modified = entry.doc.modified
        title = entry.doc.title
        body = entry.doc.body
    }

    private func matches(_ document: Document) -> Bool {
        document.id == key.document && document.modified == modified &&
            document.title.utf8.elementsEqual(title.utf8) && document.body.utf8.elementsEqual(body.utf8)
    }

    @MainActor func check(_ model: Workspace) throws {
        guard let entry = model.materialEntry(key), model.canSwitchEditor,
              entry.mode == mount.mode, entry.library.root.path == mount.path,
              entry.library.revision == revision, matches(entry.doc),
              entry.library.pendingIdentities[key.document] == nil,
              model.writingReader?.writing == nil, let drafts = model.drafts,
              !drafts.items.contains(where: { $0.libraryID == key.library && $0.documentID == key.document })
        else { throw SOPPreview.sourceChanged }
        if let tab = model.editor(for: key),
           tab.needsDecision || tab.sourceChanged || tab.pendingInput || tab.closing {
            throw SOPPreview.sourceChanged
        }
    }

    func verifyDisk(home: URL) throws {
        try Task.checkCancellation()
        let library = try LibraryStore.loadSelection(at: mount.url, ids: [key.document], expectedLibraryID: key.library)
        guard library.id == key.library, library.revision == revision,
              library.pendingIdentities[key.document] == nil,
              let row = library.documents.first(where: { $0.id == key.document }), matches(row)
        else { throw SOPPreview.sourceChanged }
        try Task.checkCancellation()
        let drafts = try DraftStore.load(home: home)
        guard !drafts.items.contains(where: { $0.libraryID == key.library && $0.documentID == key.document })
        else { throw SOPPreview.sourceChanged }
    }
}

struct SOPProjects: Sendable {
    let options: [PlanFacet]
    let labels: [String: String]
    let writable: Bool
    let capacity: Int
    private let projectParents: [String: String]
    private let folderParents: [String: String]

    func folders(of project: String) -> [String] {
        // The catalog checks missing ancestors, cycles and depth before indexing.
        var path = [String]()
        var cursor = projectParents[project]
        while let key = cursor, path.count < PlanPolicy.maxDepth {
            path.append(key)
            cursor = folderParents[key]
        }
        return path
    }

    init(items: [PlanItem], catalog: OmniCatalog?, work: PlanWorkScope,
         customer: OmniCustomerScope?, inspecting: Bool = false) throws {
        guard let catalog, inspecting || catalog.supportsWriting else { throw OmniWritePolicy.refresh }
        try catalog.validate(items: items)
        projectParents = Dictionary(uniqueKeysWithValues: catalog.projects.compactMap { project in
            project.folderID.map { (project.id, $0) }
        })
        folderParents = Dictionary(uniqueKeysWithValues: catalog.folders.compactMap { folder in
            folder.parentID.map { (folder.id, $0) }
        })
        let scope = try work.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        var members: Set<String>?
        if let customer {
            guard customer.tagID == nil, let selection = try OmniFolderIndex(catalog: catalog, work: scope)
                .resolve(customer) else { throw OmniFolderIndex.unavailable }
            members = selection.projectIDs
        }
        let active = Set(catalog.projects.compactMap { project -> String? in
            guard project.status == .active, project.repeating != true, scope.allowsProject(project.id),
                  members?.contains(project.id) != false else { return nil }
            return project.id
        })
        guard !active.isEmpty else { throw SOPPreview.noProjects }
        let directory = try catalog.projectFacets()
        options = directory.filter { active.contains($0.id) }
        let names = try OmniFacetList(directory)
        labels = Dictionary(uniqueKeysWithValues: names.entries.compactMap {
            active.contains($0.id) ? ($0.id, $0.label) : nil
        })
        writable = catalog.supportsWriting
        capacity = writable ? min(PlanPolicy.maxRemote - catalog.taskIDs.count, PlanPolicy.maxItems - items.count) : .zero
        guard inspecting || capacity > .zero else { throw PlanArchivePolicy.full }
    }
}

struct SOPPreview: Sendable {
    static let noProjects = Problem("当前范围内没有已核实的活动项目。请刷新并核对工作范围。")
    static let sourceChanged = Problem("来源有未保存的编辑或资料已变化。请保存并重新选择。")
    static let selection = Problem("请选定活动项目、步骤及其全部上级。不能单独创建空分组。")
    static let failed = "无法核对已保存的正文或本机计划。请刷新后重新选择。"
    let source: SOPSource
    let outline: SOPOutline
    let projects: SOPProjects
    let customer: OmniCustomerScope?
    let version: UUID
    let permit: OmniAutomation.Permit

    @MainActor static func checkAccess(_ model: Workspace, permit: OmniAutomation.Permit) throws {
        guard model.companionEnabled, permit.current else { throw ExtensionPreferences.unavailable }
        guard !model.inProgress, !model.omniWrites.busy, model.omniRefresh.reading == nil,
              !model.omniRefresh.requiresRefresh, model.plans.issue == nil else { throw OmniWritePolicy.pending }
    }

    @MainActor func check(_ model: Workspace) throws {
        try Self.checkAccess(model, permit: permit)
        try SOPAccess(model, customer: customer).check()
        try source.check(model)
        try model.plans.checkRevision(version)
    }

    @MainActor func recheck(_ model: Workspace) async throws {
        try Task.checkCancellation()
        try check(model)
        let home = model.files.home
        let job = Task.detached(priority: .userInitiated) { try source.verifyDisk(home: home) }
        try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        try Task.checkCancellation()
        try check(model)
    }

    @MainActor static func prepare(_ entry: Entry, in model: Workspace, customer: OmniCustomerScope?,
                                   inspecting: Bool = true) async throws -> Self {
        let permit = model.omniRefresh.permit
        try checkAccess(model, permit: permit)
        let access = SOPAccess(model, customer: customer)
        let source = try SOPSource(entry)
        try source.check(model)
        let store = model.plans
        let version = store.generation, home = model.files.home
        let items = store.items, work = store.preferences.workScope, catalog = store.catalog
        let job = Task.detached(priority: .userInitiated) {
            try access.check()
            try source.verifyDisk(home: home)
            let outline = try SOPOutline(source.body, inspecting: inspecting)
            let projects = try SOPProjects(items: items, catalog: catalog, work: work,
                                           customer: customer, inspecting: inspecting)
            return Self(source: source, outline: outline, projects: projects, customer: customer,
                        version: version, permit: permit)
        }
        let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                          onCancel: { job.cancel() })
        try Task.checkCancellation()
        try result.check(model)
        PlanArchivePolicy.log.debug("SOP source and project preview verified locally")
        return result
    }

    /// No implicit expansion: every line, including a required ancestor, has
    /// to be part of the explicit selection. Return in original tree order.
    func selected(projectIDs: [String], nodes: Set<Int>, reused: Set<Int> = []) throws -> [SOPOutline.Node] {
        guard projectIDs.count == TaskFacetSelection.projectLimit, let project = projectIDs.first,
              TaskLinkPolicy.validID(project), projects.labels[project] != nil,
              !nodes.isEmpty, nodes.count <= outline.nodes.count else { throw Self.selection }
        guard projects.writable else { throw OmniWritePolicy.refresh }
        guard nodes.subtracting(reused).count <= projects.capacity else { throw PlanArchivePolicy.full }
        let chosen = outline.nodes.filter { nodes.contains($0.id) }
        guard chosen.count == nodes.count else { throw Self.selection }
        let parents = Set(chosen.compactMap(\.parentID))
        guard parents.isSubset(of: nodes), chosen.allSatisfy({ $0.kind == .step || parents.contains($0.id) })
        else { throw Self.selection }
        return chosen
    }
}
