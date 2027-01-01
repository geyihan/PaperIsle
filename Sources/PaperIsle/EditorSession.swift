import SwiftUI
import Combine
import IsleCore
import OSLog

enum WritingPolicy {
    static let debounce: Duration = .milliseconds(700)
    static let committed = "已保存"
    static let unchanged = "尚未修改"
    static let waiting = "正在暂存…"
    static let saved = "已存入本机草稿箱"
    static let notStaged = "草稿未暂存"
    static let invalidTitle = "标题为空、包含控制字符或超出长度限制。"
    static let newAttachment = "草稿只记下资料名称。重新打开时，添加和移除操作需重新选择。"
    static let recoveredAttachments = "草稿未恢复附件操作。保存前请核对下方资料。"
    static let stale = Problem("原文或目标位置已变化。本次未保存，请核对最新内容。")
    static let organizationUnavailable = Problem("知识库已更新、只读或正忙，未修改。")
    static let organizationConflict = Problem("整理与正在编辑的笔记或草稿冲突。请先核对目录和标签，本次整理未写入。")
    static let folderInUse = Problem("仍有笔记标签页或草稿准备保存到这个文件夹，请先更改保存位置。")
    static let organizationWriteFailed = "整理已保存，但本机草稿未同步。原草稿仍保留，请核对草稿箱和未保存的标签页。"
    static let copyAction = "另存为新草稿"
    static let copyNotice = "保留原文和旧草稿。新草稿保留文字、正文配图、标签、属性和待添加的资料名称。"
    static let copySaved = "已另存为本机草稿。请核对保存位置和资料，再保存为新笔记。"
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
    var pasted: [NoteImage]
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
        pasted = recovered?.pasted ?? []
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

    /// Only explicitly entered fields may cross to a fresh document. Selected
    /// file URLs become reminders. Original source IDs and removals stay behind.
    func independentDraft(in library: Library) throws -> DraftRecord {
        var copy = self
        copy.libraryID = library.id
        copy.folderID = nil
        copy.removedIDs = []
        copy.pendingRemovals = []
        return try copy.draft(id: UUID(), library: library, original: Document(title: "", body: ""), existing: false)
    }

    func draft(id: UUID, library: Library, original: Document, existing: Bool, updated: Date = Date(),
               checkpoint: DraftRecord.Checkpoint = .current) throws -> DraftRecord {
        guard library.id == libraryID else { throw WritingPolicy.stale }
        var imported = files.map(\.lastPathComponent)
        var removed = original.sources.filter { removedIDs.contains($0.id) }.map(\.name)
        // A restored name is only a reminder. Never turn it into a path or an attachment ID.
        imported += pendingFiles.filter { !imported.contains($0) }
        removed += pendingRemovals.filter { !removed.contains($0) }
        return try DraftRecord(id: id, library: library, original: original, existing: existing, folderID: folderID,
                               title: title, body: body, tags: tags, attributes: attributes,
                               fileNames: imported, removedNames: removed, pasted: pasted, updated: updated,
                               checkpoint: checkpoint)
    }
}

@MainActor
final class EditorSession: ObservableObject, Identifiable {
    let reading: ReadOnlyTab?
    var isReadOnly: Bool { reading != nil }
    private(set) var original: Document
    private(set) var existing: Bool
    private(set) var asCopy: Bool
    private(set) var openedRoot: URL
    private var initial: EditorInput
    private var selectedRoot: URL?

    func acceptsCommandTarget(_ library: Library) -> Bool {
        guard library.id == input.libraryID else { return false }
        if library.id == initial.libraryID { return library.root == openedRoot }
        // Only an unsaved document can change libraries in the editor.
        return !existing && (workspace == nil || selectedRoot == library.root)
    }
    let id: UUID
    private var resumed: Bool
    private weak var workspace: Workspace?
    let panels = WritingPanels()
    enum Command { case focus, outline, inspector }
    let commands = PassthroughSubject<Command, Never>()
    weak var markdown: MarkdownSession?
    var resumePosition: EditorPosition?
    var restorationDraft: DraftRecord? { lastRecord }
    private var operation: Task<Void, Never>?
    private var lastRecord: DraftRecord?
    private var retainedAfterCommit = false
    private var storedInput: EditorInput?
    private var organizing = false
    private var resumeCheckpoint = false

    // The native undo stack can reinsert a link after the edited body dropped it.
    // Keep bounded bytes for this session only. Checkpoints store just live links.
    private var pasteHistory = [NoteImage]()
    func rememberPaste(_ image: NoteImage) throws {
        guard !isReadOnly, !closing, !sourceChanged else { throw WritingPolicy.stale }
        if pasteHistory.contains(where: { $0.digest == image.digest }) { return }
        guard pasteHistory.reduce(image.bytes.count, { $0 + $1.bytes.count }) <= Policy.maxBatchBytes else {
            throw NoteImage.invalid
        }
        pasteHistory.append(image)
    }

    func knownPaste(_ digest: String) -> NoteImage? { pasteHistory.first { $0.digest == digest } }

    // Tab badges and close menus query this for every sibling. Compare the
    // exact bytes only when input changes, including undo and save adoption.
    private var differsFromInitial = false
    @Published private var editableInput: EditorInput {
        didSet {
            differsFromInitial = editableInput != initial || !editableInput.body.utf8.elementsEqual(initial.body.utf8)
        }
    }
    var input: EditorInput {
        get { editableInput }
        set {
            // Reject changes before publishing. Mutating @Published again from
            // its own observer can recursively invoke the synthesized setter.
            guard !isReadOnly else { return }
            let oldValue = editableInput
            if newValue.libraryID != oldValue.libraryID {
                selectedRoot = workspace?.writable.first { $0.id == newValue.libraryID }?.library.root
            }
            var next = newValue
            if !pasteHistory.isEmpty {
                next.pasted = pasteHistory.filter { image in
                    !original.sources.contains { $0.digest == image.digest } && NoteImage.used(image.path, in: next.body)
                }
            }
            editableInput = next
            if newValue.libraryID != oldValue.libraryID || newValue.folderID != oldValue.folderID {
                workspace?.commandDestinationChanged(self)
            }
            guard workspace != nil, !closing,
                  newValue != oldValue || !newValue.body.utf8.elementsEqual(oldValue.body.utf8) else { return }
            error = ""
            if organizing { resumeCheckpoint = true }
            else { schedule() }
        }
    }
    @Published private(set) var closing = false
    @Published private(set) var sourceChanged = false
    @Published private(set) var draftStatus = WritingPolicy.unchanged
    @Published private(set) var draftIssue = ""
    @Published var error = ""

    convenience init(library: Library, document: Document, files: [URL], recovered: DraftRecord? = nil, asCopy: Bool = false) {
        self.init(library: library, document: document, files: files, recovered: recovered, asCopy: asCopy, reading: nil)
    }

    convenience init?(reading entry: Entry, in shelves: [Shelf]) {
        let reference = ReadOnlyTab(entry)
        guard let live = reference.resolve(in: shelves) else { return nil }
        self.init(library: live.library, document: live.doc, files: [], recovered: nil, asCopy: false, reading: reference)
    }

    private init(library: Library, document: Document, files: [URL], recovered: DraftRecord?, asCopy: Bool,
                 reading: ReadOnlyTab?) {
        self.reading = reading
        openedRoot = library.root
        original = document
        existing = library.documents.contains { $0.id == document.id }
        self.asCopy = asCopy
        let values = EditorInput(library: library, original: document, files: files, recovered: recovered, asCopy: asCopy)
        initial = values
        pasteHistory = values.pasted
        editableInput = values
        let prior = asCopy ? nil : recovered
        id = prior?.id ?? UUID()
        lastRecord = prior
        resumed = prior != nil
        storedInput = prior == nil ? nil : values
        if prior != nil { draftStatus = WritingPolicy.saved }
    }

    var attachmentCount: Int { input.files.count + input.pasted.count + original.sources.count - input.removedIDs.count }
    var available: Int { Policy.maxFiles - attachmentCount }
    var hasEdits: Bool {
        guard !isReadOnly else { return false }
        if resumed || asCopy { return true }
        if !existing {
            return !input.files.isEmpty || !input.body.isEmpty || !input.title.isEmpty ||
                !input.attributes.isEmpty || input.tags != initial.tags
        }
        return differsFromInitial
    }
    var key: EntryKey { EntryKey(library: input.libraryID, document: original.id) }
    var tabName: String { input.title.clean.isEmpty ? TabPolicy.untitled : input.title.clean }
    var pendingInput: Bool {
        markdown?.hasPendingInput == true || markdown?.table != nil || markdown?.writing != nil
    }
    var needsDecision: Bool { hasEdits || lastRecord != nil || operation != nil }
    private var checkpointIsCurrent: Bool {
        storedInput == input && storedInput?.body.utf8.elementsEqual(input.body.utf8) == true
    }
    private var conflictTarget: Library? {
        guard let library = workspace?.writable.first(where: { $0.id == input.libraryID })?.library,
              library.markdownNative, acceptsCommandTarget(library),
              !existing || (library.id == initial.libraryID && library.root == openedRoot)
        else { return nil }
        if sourceChanged { return library }
        if let folder = input.folderID, !library.folders.contains(where: { $0.id == folder }) { return library }
        return nil
    }
    var canKeep: Bool { hasEdits && (!sourceChanged || checkpointIsCurrent || conflictTarget != nil) }
    var ready: Bool {
        !isReadOnly && !sourceChanged && !input.title.clean.isEmpty && input.title.clean.count <= Policy.maxName &&
        input.body.count <= Policy.maxNote && (!input.body.clean.isEmpty || attachmentCount > 0) &&
        available >= 0 && AttributeDraft.issue(input.attributes) == nil && !input.needsAttachmentReview
    }

    func attach(to model: Workspace) {
        guard !isReadOnly, !closing else { return }
        workspace = model
        if model.drafts == nil { draftIssue = DraftPolicy.unavailable.message }
        if !resumed && hasEdits { schedule() }
    }

    func detach() {
        workspace = nil
    }

    /// Recheck on shelf changes instead of scanning the library on each
    /// keystroke. Writes still revalidate the destination independently.
    func checkSource(in library: Library?) {
        guard !isReadOnly, existing else { return }
        let current = library?.documents.first(where: { $0.id == original.id })
        let changed = library?.id != initial.libraryID || library?.root != openedRoot ||
            current != original || current?.body.utf8.elementsEqual(original.body.utf8) != true
        if sourceChanged != changed {
            sourceChanged = changed
            if changed, hasEdits, conflictTarget != nil, !checkpointIsCurrent, !organizing {
                schedule(immediate: true)
            }
        }
    }

    private func destination(_ state: EditorInput, in model: Workspace) throws -> Library {
        guard let library = model.writable.first(where: { $0.id == state.libraryID })?.library,
              state.folderID == nil || library.folders.contains(where: { $0.id == state.folderID })
        else { throw WritingPolicy.stale }
        let current = library.documents.first { $0.id == original.id }
        if existing {
            guard library.id == initial.libraryID, library.root == openedRoot, current == original,
                  current?.body.utf8.elementsEqual(original.body.utf8) == true else { throw WritingPolicy.stale }
        } else if current != nil { throw WritingPolicy.stale }
        return library
    }

    private func schedule(immediate: Bool = false) {
        draftStatus = WritingPolicy.waiting
        let prior = operation
        prior?.cancel()
        operation = Task { [weak self] in
            // A cancelled task may already be writing to disk. Adopt its result before
            // starting the next mutation so an old autosave cannot resurrect a draft.
            await prior?.value
            do {
                if !immediate { try await Task.sleep(for: WritingPolicy.debounce) }
                try Task.checkCancellation()
                guard let self else { return }
                try await self.autosave()
            } catch {
                if !Task.isCancelled {
                    self?.draftStatus = WritingPolicy.notStaged
                    self?.draftIssue = error.localizedDescription
                }
            }
            if !Task.isCancelled { self?.operation = nil }
        }
    }

    private func autosave() async throws {
        var retries = DraftPolicy.checkpointRetries.makeIterator()
        while true {
            try Task.checkCancellation()
            do { return try await checkpoint() }
            catch let busy as DraftPolicy.Contention {
                guard retainedAfterCommit, let delay = retries.next() else { throw busy }
                draftIssue = busy.localizedDescription
                draftStatus = WritingPolicy.notStaged
                DraftPolicy.log.info("Waiting to retry an interrupted checkpoint")
                try await Task.sleep(for: delay)
            }
        }
    }

    private func checkpoint() async throws {
        guard let workspace else { throw WritingPolicy.stale }
        let snapshot = input
        if hasEdits {
            if !checkpointIsCurrent {
                let conflict = conflictTarget
                let library = try conflict ?? destination(snapshot, in: workspace)
                let key = id, document = original, editing = existing
                let record = try await Task.detached(priority: .utility) {
                    try snapshot.draft(id: key, library: library, original: document, existing: editing,
                                       checkpoint: conflict == nil ? .current : .externalConflict)
                }.value
                try await workspace.replaceDraft(lastRecord, with: record, afterCommit: retainedAfterCommit)
                retainedAfterCommit = false
                lastRecord = record
                storedInput = snapshot
            }
        } else if let record = lastRecord {
            try await workspace.replaceDraft(record, with: nil)
            retainedAfterCommit = false
            lastRecord = nil
            storedInput = nil
        }
        if snapshot == input {
            draftIssue = ""
            draftStatus = lastRecord == nil ? WritingPolicy.unchanged : WritingPolicy.saved
        }
    }

    enum Action { case save, keep, discard }

    /// The same tab becomes an existing document after the first save. Adopt
    /// the committed document (including the imported sources) as the new base.
    /// Keep the text view and its native history attached throughout.
    private func persist(in workspace: Workspace) async throws {
        let library = try destination(input, in: workspace)
        let doc = try input.document(from: original)
        try await workspace.save(doc, in: library, files: input.files, removing: input.removedIDs,
                                 images: input.pasted, finishing: lastRecord, editor: self)
        guard let current = workspace.writable.first(where: { $0.id == library.id })?.library,
              let saved = current.documents.first(where: { $0.id == doc.id }) else { throw WritingPolicy.stale }
        let retained = lastRecord.map { workspace.drafts?.items.contains($0) == true } ?? false
        try adopt(saved, in: current, retainedDraft: retained)
    }

    func adopt(_ saved: Document, in current: Library, retainedDraft: Bool) throws {
        guard !isReadOnly, current.id == key.library, saved.id == key.document,
              let stored = current.documents.first(where: { $0.id == saved.id }),
              stored == saved, stored.body.utf8.elementsEqual(saved.body.utf8),
              saved.body.utf8.elementsEqual(input.body.utf8) else { throw WritingPolicy.stale }
        original = saved
        sourceChanged = false
        openedRoot = current.root
        existing = true
        asCopy = false
        resumed = false
        let committed = EditorInput(library: current, original: saved, files: [], recovered: nil, asCopy: false)
        initial = committed
        input = committed
        storedInput = nil
        // A failed cleanup must not make a subsequent autosave overwrite an
        // unrelated draft. Keep the exact prior value for the next comparison.
        retainedAfterCommit = retainedDraft
        if retainedDraft {
            draftIssue = TabPolicy.cleanup
        } else {
            lastRecord = nil
            draftIssue = ""
        }
        draftStatus = WritingPolicy.committed
        error = ""
    }

    private func stopPendingWrite() async {
        operation?.cancel()
        await operation?.value
        operation = nil
    }

    // Drain a write already in flight before the workspace reserves the
    // draft queue. Never wait for a tab while holding that queue.
    func pauseOrganization() async {
        organizing = true
        resumeCheckpoint = operation != nil
        await stopPendingWrite()
    }

    func resumeOrganization() {
        organizing = false
        guard resumeCheckpoint else { return }
        resumeCheckpoint = false
        if hasEdits {
            if !checkpointIsCurrent { schedule() }
            else if draftStatus == WritingPolicy.waiting { draftStatus = WritingPolicy.saved }
        } else if lastRecord != nil { schedule() }
        else if draftStatus == WritingPolicy.waiting { draftStatus = WritingPolicy.unchanged }
    }

    func adoptOrganization(_ update: OrganizationCommit.Update, snapshot: OrganizationCommit.Editor,
                           archive: DraftStore?, failed: Bool) {
        guard !isReadOnly else { return }
        original = update.document
        initial.folderID = original.folderID
        initial.tags = original.tags.joined(separator: LibraryTags.separator)
        // Only replace the metadata that was inspected. The editor stays
        // mounted and keeps its own undo history, selection and attachment IDs.
        var next = input
        if next.folderID == snapshot.input.folderID { next.folderID = update.input.folderID }
        if next.tags.utf8.elementsEqual(snapshot.input.tags.utf8) { next.tags = update.input.tags }
        input = next
        guard let prior = lastRecord, !retainedAfterCommit else { return }
        guard !failed, let record = archive?.items.first(where: { $0.id == prior.id }) else {
            retainedAfterCommit = true
            storedInput = nil
            draftStatus = WritingPolicy.notStaged
            draftIssue = WritingPolicy.organizationWriteFailed
            resumeCheckpoint = hasEdits
            return
        }
        lastRecord = record
        storedInput = update.input
        draftStatus = WritingPolicy.saved
        draftIssue = ""
    }

    var canSaveAsNewDraft: Bool {
        guard existing, hasEdits else { return false }
        if sourceChanged || !error.isEmpty { return true }
        guard !draftIssue.isEmpty, let workspace else { return false }
        return (try? destination(input, in: workspace)) == nil
    }

    /// Keep the original tab until an independent local checkpoint exists.
    /// A subsequent explicit save is the only operation that adds a document.
    @discardableResult
    func saveAsNewDraft() async -> Bool {
        guard let workspace, workspace.activeEditor === self, workspace.canSwitchEditor,
              canSaveAsNewDraft, !pendingInput else { return false }
        guard let target = workspace.writable.first(where: { $0.id == key.library && $0.library.root == openedRoot })
                ?? workspace.writable.first(where: { $0.mode == .local }) else {
            error = WritingPolicy.stale.message
            return false
        }
        workspace.inProgress = true
        closing = true
        defer { closing = false; workspace.inProgress = false }
        await stopPendingWrite()
        let snapshot = input, library = target.library
        let source = workspace.writable.first { $0.id == key.library && $0.library.root == openedRoot }?.library
        let owner = original.id
        do {
            let record = try await Task.detached(priority: .userInitiated) {
                var ready = snapshot
                ready.pasted = try ImagePaste.forCopy(body: snapshot.body, pasted: snapshot.pasted, document: owner, in: source)
                return try ready.independentDraft(in: library)
            }.value
            guard let blank = record.original(in: library) else { throw DraftPolicy.changed }
            try await workspace.replaceDraft(nil, with: record)
            guard workspace.activeEditor === self, input == snapshot,
                  input.body.utf8.elementsEqual(snapshot.body.utf8) else { throw DraftPolicy.stale }
            let copy = EditorSession(library: library, document: blank, files: [], recovered: record)
            copy.resumePosition = EditorPosition.capture(self) ?? resumePosition
            try workspace.tabState.replaceActive(self, with: copy)
            detach()
            copy.attach(to: workspace)
            workspace.notify(WritingPolicy.copySaved)
            Desktop.log.info("Recovered conflicting input as independent draft")
            return true
        } catch {
            self.error = error.localizedDescription
            draftIssue = error.localizedDescription
            draftStatus = WritingPolicy.notStaged
            Desktop.log.error("Independent draft rejected; kept editing session")
            return false
        }
    }

    /// Saving is a checkpoint. Only an explicit close releases this session.
    @discardableResult
    func finish(_ action: Action, dismiss: Bool? = nil) async -> Bool {
        guard !isReadOnly, let workspace, !closing, !workspace.inProgress, !workspace.leavingEditors,
              workspace.editors.batchTarget == nil || (workspace.editors.batchTarget === self && action == .save),
              workspace.editorTabs.contains(where: { $0 === self }) else { return false }
        guard markdown?.view?.inlineTable.finish() != false else { return false }
        guard !pendingInput else {
            error = MarkdownPolicy.composition.localizedDescription
            return false
        }
        closing = true
        await stopPendingWrite()
        do {
            switch action {
            case .save:
                try await persist(in: workspace)
            case .keep:
                try await checkpoint()
                if let lastRecord {
                    try await workspace.verifyEditorDrafts([lastRecord])
                    workspace.notify("已存入本机草稿箱")
                }
            case .discard:
                if let record = lastRecord { try await workspace.replaceDraft(record, with: nil) }
            }
            Desktop.log.info("Editor tab action completed")
            if dismiss ?? (action != .save) {
                workspace.releaseEditor(self, remember: action != .discard)
            } else {
                closing = false
            }
            return true
        } catch is LibraryLayoutPrompt.Cancelled {
            closing = false
            schedule()
            workspace.notify(LibraryLayoutPrompt.cancelledSave)
            return false
        } catch {
            closing = false
            self.error = error.localizedDescription
            if action == .save { schedule() }
            else {
                draftIssue = error.localizedDescription
                draftStatus = WritingPolicy.notStaged
            }
            Desktop.log.error("Editor tab action rejected")
            return false
        }
    }

    /// Input may return to its initial value after an intermediate checkpoint.
    /// Verify the entire stored input and rule out any queued replacement.
    func readyForExit(since start: EditorInput, verified record: DraftRecord?) -> Bool {
        guard !pendingInput, operation == nil, input == start, input.body.utf8.elementsEqual(start.body.utf8),
              lastRecord == record else { return false }
        guard let record else { return !needsDecision }
        return hasEdits && checkpointIsCurrent && record.body.utf8.elementsEqual(start.body.utf8)
    }

    /// An interrupted group close leaves every tab intact, including those
    /// whose drafts had already reached disk before a later write failed.
    func stageForExit() async throws {
        guard !isReadOnly else { return }
        guard !closing, !pendingInput else { throw MarkdownPolicy.composition }
        await stopPendingWrite()
        do { try await checkpoint() }
        catch {
            draftIssue = error.localizedDescription
            draftStatus = WritingPolicy.notStaged
            throw error
        }
    }
}
