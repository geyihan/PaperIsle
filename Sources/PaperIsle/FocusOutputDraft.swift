import SwiftUI
import Observation
import IsleCore
import IsleStorage
import OSLog

/// An in-memory draft. Normal editor autosaving must not create a file before
/// the explicit save. Once committed only the separate local link may be retried.
@MainActor @Observable
final class FocusOutputDraft: Identifiable {
    let id = UUID()
    let target: FocusMaterialTarget
    let libraryName: String
    private let mount: Mount
    private let revision: UUID
    private let original: Document
    var title: String
    var body: String
    private(set) var saving = false
    private(set) var saved: Document?
    private(set) var linking = false
    private(set) var linked = false
    private(set) var committed = false

    init(model: Workspace, target: FocusMaterialTarget) throws {
        try target.validate(model)
        guard let focus = model.focusSession, let shelf = model.writable.first(where: { $0.mode == .local })
        else { throw WritingPolicy.stale }
        self.target = target
        libraryName = shelf.displayName
        mount = shelf.mount
        revision = shelf.library.revision
        title = target.item.title
        body = focus.noteDraft
        original = Document(title: target.item.title, body: focus.noteDraft)
    }

    func destination(in model: Workspace) -> Library? {
        guard let shelf = model.writable.first(where: { $0.mount == mount }),
              shelf.library.revision == revision else { return nil }
        return shelf.library
    }

    func save(in model: Workspace) async throws {
        guard !saving, !committed else { throw WritingPolicy.stale }
        try Task.checkCancellation()
        try target.validate(model)
        try model.plans.checkRevision(target.version)
        guard let library = destination(in: model),
              !library.documents.contains(where: { $0.id == original.id })
        else { throw WritingPolicy.stale }
        try PlanPolicy.checkInput(title, FocusOutputUI.title, limit: Policy.maxName)
        guard body.utf8.count <= Policy.maxRecord, !body.clean.isEmpty else { throw DraftPolicy.invalid }
        var input = EditorInput(library: library, original: original, files: [], recovered: nil, asCopy: false)
        input.title = title
        input.body = body
        let document = try input.document(from: original)
        saving = true
        defer { saving = false }
        try await model.save(document, in: library, files: [])
        committed = true
        let key = EntryKey(library: mount.id, document: document.id)
        guard let entry = model.materialEntry(key), entry.mode == .local,
              entry.library.root.path == mount.path, entry.doc.title == document.title,
              entry.doc.body.utf8.elementsEqual(document.body.utf8) else {
            throw FocusOutputUI.unverified
        }
        saved = entry.doc
        PlanArchivePolicy.log.info("Focus output saved locally, awaiting link confirmation")
    }

    func link(in model: Workspace) async throws {
        try Task.checkCancellation()
        guard committed, let saved, !saving, !linking, !linked else { throw FocusOutputUI.unverified }
        // Unrelated plan edits are safe only after rechecking the exact task,
        // occurrence, current scope, session and original authorization.
        try target.validate(model, allowUnrelatedEdits: true)
        let key = EntryKey(library: mount.id, document: saved.id)
        guard let entry = model.materialEntry(key), entry.mode == .local,
              entry.library.root.path == mount.path, entry.doc == saved else { throw FocusOutputUI.unverified }
        linking = true
        defer { linking = false }
        // The editor's shelf may predate an external write. Compare only the
        // committed document, without loading arbitrary unselected note bodies.
        let root = entry.library.root
        let expectedRevision = entry.library.revision
        let disk = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.loadSelection(at: root, ids: [key.document])
        }.value
        try Task.checkCancellation()
        try target.validate(model, allowUnrelatedEdits: true)
        guard disk.id == key.library, disk.revision == expectedRevision,
              disk.documents.first(where: { $0.id == key.document }) == saved,
              model.isTaskSourceCurrent(entry), model.materialEntry(key)?.doc == saved else {
            throw FocusOutputUI.unverified
        }
        try model.plans.setMaterial(.init(key: key, anchor: nil), on: target.item,
                                    linked: true, version: model.plans.generation)
        linked = true
        PlanArchivePolicy.log.info("Focus output linked to local plan")
    }
}

private enum FocusOutputUI {
    static let heading = "将专注备注保存为笔记"
    static let title = "笔记标题"
    static let body = "笔记内容"
    static let destination = "保存到"
    static let task = "当前任务"
    static let hint = "取消会放弃此处的编辑，原任务备注和计时保持不变。保存后可另行确认关联。"
    static let saved = "笔记已保存。是否作为补充资料关联到当前任务？"
    static let save = "保存笔记"
    static let cancel = "取消"
    static let close = "保留笔记，不关联"
    static let link = "确认关联"
    static let retry = "重新核对并关联"
    static let failed = "未能关联，笔记已保留。可重试，或在「添加资料」中重新选择。"
    static let unverified = Problem("笔记已保存，当前无法确认修订。请从知识库核对后手动关联。")
    static let lines = 2
}

struct FocusOutputSheet: View {
    private typealias UI = FocusOutputUI
    @ObservedObject var model: Workspace
    @Bindable var draft: FocusOutputDraft
    @Environment(\.dismiss) private var dismiss
    @UIState private var issue: String?
    @UIState private var submission: Task<Void, Never>?
    private var submitting: Bool { submission != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text(UI.heading).font(.headline)
            LabeledContent(UI.destination) { Text(verbatim: draft.libraryName) }
            LabeledContent(UI.task) { Text(verbatim: draft.target.item.title).lineLimit(UI.lines) }
            if draft.committed {
                Text(verbatim: draft.saved?.title ?? draft.title).font(.title3).lineLimit(UI.lines)
                Text(draft.saved == nil ? UI.unverified.message : UI.saved)
            } else {
                if let destination = draft.destination(in: model) {
                    MCPDestinationNotice(library: destination, folderID: nil)
                } else {
                    Text(WritingPolicy.stale.message).foregroundStyle(.secondary)
                }
                TextField(UI.title, text: $draft.title).disabled(submitting)
                TextEditor(text: $draft.body).accessibilityLabel(UI.body).disabled(submitting)
                Text(UI.hint).font(.caption).foregroundStyle(Ink.secondary)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.red).textSelection(.enabled) }
            Spacer(minLength: .zero)
            HStack {
                if submitting { ProgressView().controlSize(.small) }
                Spacer()
                Button(draft.committed ? UI.close : UI.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(submitting)
                if draft.committed {
                    Button(issue == nil ? UI.link : UI.retry) {
                        guard !submitting else { return }
                        submission = Task { @MainActor in
                            defer { submission = nil }
                            do {
                                try await draft.link(in: model)
                                if !Task.isCancelled { dismiss() }
                            }
                            catch {
                                issue = UI.failed
                                PlanArchivePolicy.log.warning("Focus output link failed, document retained")
                            }
                        }
                    }.disabled(submitting || draft.saved == nil || draft.linked || model.inProgress)
                } else {
                    Button(UI.save) {
                        guard !submitting else { return }
                        issue = nil
                        submission = Task { @MainActor in
                            defer { submission = nil }
                            do { try await draft.save(in: model) }
                            catch {
                                issue = error.localizedDescription
                                PlanArchivePolicy.log.warning("Focus output save or verification failed")
                            }
                        }
                    }.disabled(submitting || model.inProgress || draft.destination(in: model) == nil)
                }
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .interactiveDismissDisabled(submitting)
        .onDisappear { submission?.cancel() }
    }
}
