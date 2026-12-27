import Foundation
import Observation
import IsleCore
import IsleStorage
import OSLog

/// A template instance owns one document identity. The planner does not
/// own the companion panel, so reuse its two storage operations directly.
@MainActor @Observable
final class ProjectTemplateNote {
    private enum Failure {
        static let duplicate = Problem("目标知识库已有同名文档或该模板实例的内容已变化。已保留原件。")
        static let stale = Problem("项目、授权或配套文档已变化。请重新核对，已保存的笔记会保留。")
    }

    private let owner: ObjectIdentifier
    private let access: SOPAccess
    private let permit: OmniAutomation.Permit
    private let version: UUID
    private let project: PlanFacet
    private let destination: Mount
    private let expected: Document
    private var revision: UUID
    private var key: EntryKey { .init(library: destination.id, document: expected.id) }
    private(set) var saved: Document?
    private(set) var linked = false
    private(set) var busy = false

    init(model: Workspace, customer: OmniCustomerScope?, project: PlanFacet, library: UUID,
         output: ProjectTemplate.Output, resolved: ProjectTemplateWorkspace.Resolution? = nil) throws {
        try Task.checkCancellation()
        try LibraryFormat.validateName(output.title)
        try MarkdownPolicy.validate(output.body)
        guard !output.body.clean.isEmpty, output.body.rangeOfCharacter(from: DraftPolicy.forbiddenBody) == nil,
              let shelf = model.writable.first(where: { $0.id == library }) else { throw Failure.stale }
        owner = ObjectIdentifier(model)
        access = SOPAccess(model, customer: customer)
        permit = model.omniRefresh.permit
        version = model.plans.generation
        self.project = project
        destination = shelf.mount
        revision = shelf.library.revision
        expected = Document(id: output.id, title: output.title, body: output.body)
        // Keep this exact generation for both actions. A new sync requires a
        // fresh preview, including customer membership and the folder path.
        try SOPPreview.checkAccess(model, permit: permit)
        try access.check()
        let store = model.plans
        let allowed: SOPProjects
        if let resolved {
            guard resolved.owner == owner, resolved.version == version, resolved.customer == customer else {
                throw Failure.stale
            }
            allowed = resolved.projects
        } else {
            allowed = try SOPProjects(items: store.items, catalog: store.catalog,
                                      work: store.preferences.workScope, customer: customer, inspecting: true)
        }
        guard allowed.options.contains(project) else { throw Failure.stale }
        if let existing = shelf.library.documents.first(where: { $0.id == expected.id }) {
            guard matches(existing) else { throw Failure.duplicate }
            saved = existing
            linked = store.projectDocuments[project.id]?.contains(key) == true
        }
        _ = try validate(model)
    }

    private func matches(_ document: Document) -> Bool {
        Self.matches(document, id: expected.id, title: expected.title, body: expected.body)
    }

    nonisolated static func matches(_ document: Document, id: UUID, title: String, body: String) -> Bool {
        document.id == id && document.title.utf8.elementsEqual(title.utf8) &&
            document.body.utf8.elementsEqual(body.utf8) && document.folderID == nil &&
            document.tags.isEmpty && document.attributes.isEmpty && document.sources.isEmpty
    }

    /// A note may have been attached to a task since it was saved. Check both
    /// types of attachment, including tasks hidden by the current work filter.
    nonisolated static func conflicts(_ key: EntryKey, project: String, items: [PlanItem]) -> Bool {
        items.contains { item in
            item.project?.id != project && (item.key == key || item.materials?.contains { $0.key == key } == true)
        }
    }

    private func validate(_ model: Workspace) throws -> Shelf {
        try Task.checkCancellation()
        try SOPPreview.checkAccess(model, permit: permit)
        try access.check()
        guard owner == ObjectIdentifier(model), model.canSwitchEditor, model.writingReader?.writing == nil,
              let shelf = model.writable.first(where: {
                  $0.mount == destination && $0.mount.path.utf8.elementsEqual(destination.path.utf8)
              }),
              shelf.library.revision == revision, model.markdownNotices[key.library] == nil,
              shelf.library.pendingIdentities[key.document] == nil,
              !shelf.library.missingReferences.contains(key.document), model.editor(for: key) == nil,
              let drafts = model.drafts, !drafts.items.contains(where: {
                  $0.libraryID == key.library && $0.documentID == key.document
              }) else { throw Failure.stale }
        try model.plans.checkRevision(version)
        try model.taskLinks.checkRevision()
        guard !model.plans.projectDocuments.contains(where: { id, keys in
            keys.contains(key) && (id != project.id || !linked)
        }), saved == nil ? !model.plans.items.contains(where: { $0.documentKeys.contains(key) }) :
            !Self.conflicts(key, project: project.id, items: model.plans.items)
        else { throw Failure.stale }
        let name = Organization.key(expected.title)
        guard !shelf.library.documents.contains(where: {
            $0.id != expected.id && Organization.key($0.title) == name
        }) else { throw Failure.duplicate }
        let current = model.materialEntry(key)?.doc
        guard current == saved, current.map(matches) != false else { throw Failure.stale }
        return shelf
    }

    func save(_ model: Workspace) async throws {
        guard !busy, saved == nil, !linked else { throw Failure.stale }
        busy = true
        defer { busy = false }
        let shelf = try validate(model)
        try await model.saveCompanionNote(expected, shelf: shelf, permit: permit)
        guard let entry = model.materialEntry(key), entry.library.root == shelf.library.root,
              matches(entry.doc) else { throw Failure.stale }
        saved = entry.doc
        revision = entry.library.revision
        PlanArchivePolicy.log.info("Project template document saved, awaiting separate association")
    }

    func link(_ model: Workspace) async throws {
        guard !busy, !linked, let saved else { throw Failure.stale }
        busy = true
        defer { busy = false }
        let shelf = try validate(model)
        guard let entry = model.materialEntry(key) else { throw Failure.stale }
        let source = try SOPSource(entry), home = model.files.home
        try await model.plans.linkCompanionNote(key, to: .project(project.id), version: version) {
            [access, permit] in
            try access.check()
            guard permit.current else { throw Failure.stale }
            try source.verifyDisk(home: home)
        } verifyAccess: {
            let current = try self.validate(model)
            guard current.library.revision == shelf.library.revision,
                  model.materialEntry(self.key)?.doc == saved else { throw Failure.stale }
        }
        linked = true
        PlanArchivePolicy.log.info("Project template document associated locally")
    }
}
