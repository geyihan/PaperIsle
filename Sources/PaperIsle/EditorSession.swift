import SwiftUI
import IsleCore
import OSLog

enum WritingPolicy {
    static let debounce: Duration = .milliseconds(700)
    static let unchanged = "尚未修改"
    static let waiting = "正在暂存…"
    static let saved = "已存入本机草稿箱"
    static let notStaged = "草稿未暂存"
    static let invalidTitle = "标题为空、包含控制字符或超出长度限制。"
    static let newAttachment = "草稿只记下资料名称。重新打开时，添加和移除操作需重新选择。"
    static let recoveredAttachments = "草稿未恢复附件操作。保存前请核对下方资料。"
    static let stale = Problem("原文或目标位置已变化。本次未保存，请先保留草稿并刷新。")
}

/// Mutable input is isolated from the immutable original, even for a resumed edit.
struct EditorInput: Equatable, Sendable {
    var libraryID: UUID {
        didSet { if libraryID != oldValue { folderID = nil } }
    }
    var folderID: UUID?
    var title: String
    var body: String
    var tags: String
    var attributes: [AttributeDraft]
    var files: [URL]
    var removedIDs = Set<UUID>()
    var pendingFiles: [String]
    var pendingRemovals: [String]

    init(library: Library, original: Document, files: [URL], recovered: DraftRecord?, asCopy: Bool) {
        libraryID = library.id
        folderID = asCopy ? nil : (recovered == nil ? original.folderID : recovered?.folderID)
        title = recovered?.title ?? original.title
        body = recovered?.body ?? original.body
        tags = recovered?.tags ?? original.tags.joined(separator: LibraryTags.separator)
        attributes = recovered?.attributes ?? AttributeDraft.rows(original.attributes)
        self.files = files
        pendingFiles = recovered?.fileNames ?? []
        pendingRemovals = asCopy ? [] : recovered?.removedNames ?? []
    }

    var needsAttachmentReview: Bool { !pendingFiles.isEmpty || !pendingRemovals.isEmpty }

    func document(from original: Document) throws -> Document {
        guard !needsAttachmentReview else { throw Problem(WritingPolicy.recoveredAttachments) }
        var updated = original
        updated.title = try title.checked("文档标题", limit: Policy.maxName)
        guard updated.title.utf8.count <= Policy.maxName * MemoryLayout<Unicode.Scalar>.size else {
            throw Problem(WritingPolicy.invalidTitle)
        }
        guard body.utf8.count <= Policy.maxRecord, body.count <= Policy.maxNote,
              body.rangeOfCharacter(from: DraftPolicy.forbiddenBody) == nil else { throw DraftPolicy.invalid }
        updated.body = body
        updated.folderID = folderID
        updated.tags = try LibraryTags.parse(tags)
        updated.attributes = try AttributeDraft.fields(attributes)
        return updated
    }

    func draft(id: UUID, library: Library, original: Document, existing: Bool) throws -> DraftRecord {
        guard library.id == libraryID else { throw WritingPolicy.stale }
        var imported = files.map(\.lastPathComponent)
        var removed = original.sources.filter { removedIDs.contains($0.id) }.map(\.name)
        // A restored name is only a reminder. Never turn it into a path or an attachment ID.
        for name in pendingFiles where !imported.contains(name) { imported.append(name) }
        for name in pendingRemovals where !removed.contains(name) { removed.append(name) }
        return try DraftRecord(id: id, library: library, original: original, existing: existing, folderID: folderID,
                               title: title, body: body, tags: tags, attributes: attributes,
                               fileNames: imported, removedNames: removed)
    }
}

@MainActor
final class EditorSession: ObservableObject {
    let original: Document
    let existing: Bool
    let asCopy: Bool
    private let opened: Library
    private let initial: EditorInput
    private let id: UUID
    private let resumed: Bool
    private weak var workspace: Workspace?
    weak var markdown: MarkdownSession?
    private var operation: Task<Void, Never>?
    private var lastRecord: DraftRecord?
    private var storedInput: EditorInput?

    @Published var input: EditorInput {
        didSet {
            guard workspace != nil, !closing,
                  input != oldValue || !input.body.utf8.elementsEqual(oldValue.body.utf8) else { return }
            error = ""
            schedule()
        }
    }
    @Published private(set) var closing = false
    @Published private(set) var draftStatus = WritingPolicy.unchanged
    @Published private(set) var draftIssue = ""
    @Published var error = ""

    init(library: Library, document: Document, files: [URL], recovered: DraftRecord? = nil, asCopy: Bool = false) {
        opened = library
        original = document
        existing = library.documents.contains { $0.id == document.id }
        self.asCopy = asCopy
        let values = EditorInput(library: library, original: document, files: files, recovered: recovered, asCopy: asCopy)
        initial = values
        input = values
        let prior = asCopy ? nil : recovered
        id = prior?.id ?? UUID()
        lastRecord = prior
        resumed = prior != nil
        storedInput = prior == nil ? nil : values
        if prior != nil { draftStatus = WritingPolicy.saved }
    }

    var attachmentCount: Int { input.files.count + original.sources.count - input.removedIDs.count }
    var available: Int { Policy.maxFiles - attachmentCount }
    private var hasEdits: Bool {
        if resumed || asCopy { return true }
        if !existing {
            return !input.files.isEmpty || !input.body.isEmpty || !input.title.isEmpty ||
                !input.attributes.isEmpty || input.tags != initial.tags
        }
        return input != initial || !input.body.utf8.elementsEqual(initial.body.utf8)
    }
    var needsDecision: Bool { hasEdits || lastRecord != nil || operation != nil }
    var canKeep: Bool { hasEdits }
    var ready: Bool {
        !input.title.clean.isEmpty && input.title.clean.count <= Policy.maxName &&
        input.body.count <= Policy.maxNote && (!input.body.clean.isEmpty || attachmentCount > 0) &&
        available >= 0 && AttributeDraft.issue(input.attributes) == nil && !input.needsAttachmentReview
    }

    func attach(to model: Workspace) {
        guard !closing else { return }
        workspace = model
        model.editorSession = self
        if model.drafts == nil { draftIssue = DraftPolicy.unavailable.message }
        if !resumed && hasEdits { schedule() }
    }

    func detach() {
        if workspace?.editorSession === self { workspace?.editorSession = nil }
    }

    private func destination(_ state: EditorInput, in model: Workspace) throws -> Library {
        guard let library = model.writable.first(where: { $0.id == state.libraryID })?.library,
              state.folderID == nil || library.folders.contains(where: { $0.id == state.folderID })
        else { throw WritingPolicy.stale }
        let current = library.documents.first { $0.id == original.id }
        if existing {
            guard library.id == opened.id, library.root == opened.root, current == original else { throw WritingPolicy.stale }
        } else if current != nil { throw WritingPolicy.stale }
        return library
    }

    private func schedule() {
        draftStatus = WritingPolicy.waiting
        let prior = operation
        prior?.cancel()
        operation = Task { [weak self] in
            // A cancelled task may already be writing to disk. Adopt its result before
            // starting the next mutation so an old autosave cannot resurrect a draft.
            await prior?.value
            do {
                try await Task.sleep(for: WritingPolicy.debounce)
                try Task.checkCancellation()
                guard let self else { return }
                try await self.checkpoint()
            } catch {
                if !Task.isCancelled {
                    self?.draftStatus = WritingPolicy.notStaged
                    self?.draftIssue = error.localizedDescription
                }
            }
            if !Task.isCancelled { self?.operation = nil }
        }
    }

    private func checkpoint() async throws {
        guard let workspace else { throw WritingPolicy.stale }
        let snapshot = input
        if hasEdits {
            if storedInput != snapshot || storedInput?.body.utf8.elementsEqual(snapshot.body.utf8) == false {
                let library = try destination(snapshot, in: workspace)
                let key = id, document = original, editing = existing
                let record = try await Task.detached(priority: .utility) {
                    try snapshot.draft(id: key, library: library, original: document, existing: editing)
                }.value
                try await workspace.replaceDraft(lastRecord, with: record)
                lastRecord = record
                storedInput = snapshot
            }
        } else if let record = lastRecord {
            try await workspace.replaceDraft(record, with: nil)
            lastRecord = nil
            storedInput = nil
        }
        if snapshot == input {
            draftIssue = ""
            draftStatus = lastRecord == nil ? WritingPolicy.unchanged : WritingPolicy.saved
        }
    }

    enum Action { case save, keep, discard }

    /// Every exit waits for pending writes. Only a successful document commit
    /// consumes a draft. A failed save remains editable and can still be recovered.
    @discardableResult
    func finish(_ action: Action, dismiss: Bool = true) async -> Bool {
        guard let workspace, !closing, !workspace.inProgress else { return false }
        guard markdown?.table == nil else { return false }
        guard markdown?.hasPendingInput != true else {
            error = MarkdownPolicy.composition.localizedDescription
            return false
        }
        closing = true
        operation?.cancel()
        await operation?.value
        operation = nil
        do {
            switch action {
            case .save:
                let library = try destination(input, in: workspace)
                let doc = try input.document(from: original)
                try await workspace.save(doc, in: library, files: input.files, removing: input.removedIDs,
                                         finishing: lastRecord)
            case .keep:
                try await checkpoint()
                if dismiss {
                    workspace.panel = nil
                    if lastRecord != nil { workspace.notify("已存入本机草稿箱") }
                }
            case .discard:
                if let record = lastRecord { try await workspace.replaceDraft(record, with: nil) }
                if dismiss { workspace.panel = nil }
            }
            detach()
            return true
        } catch {
            closing = false
            self.error = error.localizedDescription
            if action == .save { schedule() }
            else {
                draftIssue = error.localizedDescription
                draftStatus = WritingPolicy.notStaged
            }
            return false
        }
    }

    func requestTermination(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard !closing, markdown?.table == nil, markdown?.hasPendingInput != true else { return .terminateCancel }
        guard needsDecision else { return .terminateNow }
        let prompt = NSAlert()
        prompt.messageText = "保留当前编辑并退出？"
        prompt.informativeText = "文字、目录、标签和属性会留在本机草稿箱。\(WritingPolicy.newAttachment)"
        prompt.addButton(withTitle: "保留草稿并退出")
        prompt.addButton(withTitle: "继续编辑")
        prompt.addButton(withTitle: "放弃草稿并退出")
        let action: Action
        switch prompt.runModal() {
        case .alertFirstButtonReturn: action = .keep
        case .alertThirdButtonReturn: action = .discard
        default: return .terminateCancel
        }
        Task {
            let success = await finish(action, dismiss: false)
            app.reply(toApplicationShouldTerminate: success)
        }
        return .terminateLater
    }
}
