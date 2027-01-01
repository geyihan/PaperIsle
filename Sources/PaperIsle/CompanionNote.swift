import Foundation
import SwiftUI
import Observation
import IsleCore
import IsleStorage
import OSLog

@MainActor @Observable
final class CompanionNote {
    enum Target {
        case task(OmniCompanionRequest.Preview)
        case project(PlanFacet)
    }

    struct Destination: Identifiable {
        let mount: Mount
        let revision: UUID
        let name: String
        var id: UUID { mount.id }
    }

    enum UI {
        static let outline = "## 工作记录\n\n## 待核实问题\n\n## 下一步"
        static let action = "新建关联笔记…"
        static let title = "笔记标题"
        static let saved = "笔记已保存。确认关联后才会更新本机计划。"
        static let unavailable = "资料或任务已变化，请核实后再操作。已保存的笔记不会删除。"
        static let height: CGFloat = 218
    }

    let request: OmniCompanionRequest
    let permit: OmniAutomation.Permit
    let target: Target
    let destinations: [Destination]
    private let original: Document
    private(set) var saved: Document?
    private(set) var busy = false
    private(set) var committed = false
    private(set) var linked = false
    var title: String
    var body: String
    var destination: UUID
    var message: String?

    init(model: Workspace, request: OmniCompanionRequest, permit: OmniAutomation.Permit, target: Target) throws {
        self.request = request
        self.permit = permit
        self.target = target
        destinations = model.writable.filter { model.markdownNotices[$0.id] == nil }.map {
            Destination(mount: $0.mount, revision: $0.library.revision, name: $0.displayName)
        }
        guard let first = destinations.first(where: { $0.mount.mode == .local }) ?? destinations.first else {
            throw WritingPolicy.stale
        }
        destination = first.id
        let name: String
        var text = UI.outline
        switch target {
        case .task(let row):
            let task = try request.checkedItem(row, in: model, permit: permit)
            guard let key = task.remoteID else { throw OmniSafety.stale }
            name = task.title
            text = "[在 OmniFocus 查看任务](\(try TaskLinkPolicy.remoteURL(key).absoluteString))" +
                DocumentAddition.paragraph + text
        case .project(let project): name = project.name
        }
        let label = String(name.prefix(Policy.maxName)).clean
        title = label
        body = text
        original = Document(title: label, body: text)
        _ = try validate(model)
    }

    private func validate(_ model: Workspace) throws -> Shelf {
        guard request.current(in: model, permit: permit), let catalog = model.plans.catalog,
              let source = destinations.first(where: { $0.id == destination }),
              let shelf = model.writable.first(where: { $0.mount == source.mount }),
              model.markdownNotices[shelf.id] == nil, committed || source.revision == shelf.library.revision else {
            throw WritingPolicy.stale
        }
        switch target {
        case .task(let row):
            let item = try request.checkedItem(row, in: model, permit: permit)
            guard (item.materials?.count ?? .zero) < MaterialPolicy.perTask else { throw MaterialPolicy.limit }
            guard item.canAddMaterials, ExistingTaskLink.canAttach(item, catalog: catalog) else {
                throw ExistingTaskLink.unavailable
            }
        case .project(let facet):
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            try model.plans.checkRevision(request.version)
            try model.taskLinks.checkRevision()
            guard case .project(let id) = request.route.target, id == facet.id,
                  try catalog.projectFacets().contains(facet),
                  catalog.projects.contains(where: { $0.id == id && $0.status != .dropped }),
                  try model.plans.preferences.workScope.resolve(catalog: catalog).allowsProject(id) else {
                throw OmniSafety.stale
            }
        }
        return shelf
    }

    func save(_ model: Workspace) async throws {
        guard !busy, !committed else { throw WritingPolicy.stale }
        try Task.checkCancellation()
        let shelf = try validate(model)
        try PlanPolicy.checkInput(title, UI.title, limit: Policy.maxName)
        guard !title.clean.isEmpty, body.utf8.count <= Policy.maxRecord, !body.clean.isEmpty else { throw DraftPolicy.invalid }
        var input = EditorInput(library: shelf.library, original: original, files: [], recovered: nil, asCopy: false)
        input.title = title
        input.body = body
        let document = try input.document(from: original)
        busy = true
        defer { busy = false }
        try await model.saveCompanionNote(document, shelf: shelf, permit: permit)
        committed = true
        let key = EntryKey(library: shelf.id, document: document.id)
        guard let entry = model.materialEntry(key), entry.library.root == shelf.library.root,
              entry.doc.title == document.title, entry.doc.body.utf8.elementsEqual(document.body.utf8) else {
            throw WritingPolicy.stale
        }
        saved = entry.doc
        PlanArchivePolicy.log.info("Companion document committed, awaiting separate confirmation")
    }

    func link(_ model: Workspace) async throws {
        guard !busy, !linked, let saved else { throw WritingPolicy.stale }
        busy = true
        defer { busy = false }
        let shelf = try validate(model)
        let key = EntryKey(library: shelf.id, document: saved.id)
        let destination: PlanStore.CompanionDestination
        switch target {
        case .task(let row): destination = .task(try request.checkedItem(row, in: model, permit: permit))
        case .project(let facet): destination = .project(facet.id)
        }
        let stamp = MaterialReviewStamp(model, customer: nil), files = model.files
        let library = shelf.library
        let revision = library.revision
        let access = permit
        try await model.plans.linkCompanionNote(key, to: destination, version: request.version) {
            try stamp.checkAccess(files)
            guard access.current else { throw WritingPolicy.stale }
            let disk = try LibraryStore.loadSelection(in: library, ids: [key.document])
            guard disk.id == key.library, disk.revision == revision,
                  disk.documents.first(where: { $0.id == saved.id }) == saved else { throw WritingPolicy.stale }
        } verifyAccess: {
            guard request.current(in: model, permit: permit), self.destination == key.library,
                  model.markdownNotices[key.library] == nil,
                  model.writable.contains(where: { $0.mount == shelf.mount && $0.library.revision == revision }),
                  let entry = model.materialEntry(key), entry.doc == saved, model.isTaskSourceCurrent(entry) else {
                throw WritingPolicy.stale
            }
            try stamp.checkAccess(files)
        }
        linked = true
        PlanArchivePolicy.log.info("Companion document associated locally")
    }
}

struct CompanionNoteEditor: View {
    @Bindable var note: CompanionNote
    let model: Workspace
    let close: () -> Void
    @UIState private var accessLost = false

    var body: some View {
        Group {
            if accessLost || !model.companionEnabled || !note.permit.current {
                VStack {
                    Text(CompanionNote.UI.unavailable)
                    Button("关闭") { model.panel = nil }.disabled(note.busy)
                }
            } else {
                editor
            }
        }
        .task {
            do { try await MaterialReviewStamp(model, customer: nil).monitorAccess(model.files) }
            catch { if !Task.isCancelled { accessLost = true } }
        }
        .interactiveDismissDisabled()
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text("关联笔记").font(.headline)
            Group {
                Picker("保存到", selection: $note.destination) {
                    ForEach(note.destinations) { row in
                        Text(verbatim: row.name + " · " + row.mount.mode.label).tag(row.id)
                    }
                }
                TextField(CompanionNote.UI.title, text: $note.title)
                Menu("追加模板") {
                    ForEach(DocumentTemplate.allCases, id: \.self) { template in
                        Button(template.rawValue) {
                            do { note.body = try DocumentAddition.join(note.body, template.body) }
                            catch { note.message = DraftPolicy.invalid.message }
                        }
                    }
                }
                TextEditor(text: $note.body).frame(height: CompanionNote.UI.height)
            }.disabled(note.busy || note.committed)
            if let message = note.message { Text(message).foregroundStyle(.orange) }
            else if note.committed { Text(CompanionNote.UI.saved) }
            else { Text("保存前仅保留在此窗口，取消会放弃输入。").foregroundStyle(.secondary) }
            HStack {
                Button(note.committed ? "仅保留笔记" : "取消") { close() }
                Spacer()
                if note.busy { ProgressView().controlSize(.small) }
                Button(note.committed ? "确认关联" : "保存笔记") {
                    Task { @MainActor in
                        note.message = nil
                        do {
                            if note.committed {
                                try await note.link(model)
                                model.panel = nil
                                model.notify("已关联笔记")
                            } else {
                                try await note.save(model)
                            }
                        } catch { note.message = (error as? Problem)?.message ?? CompanionNote.UI.unavailable }
                    }
                }.disabled(note.committed && note.saved == nil)
            }.disabled(note.busy)
        }
    }
}
