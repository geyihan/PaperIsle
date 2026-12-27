import AppKit
import Combine
import IsleCore
import OSLog

enum FocusJotSelection {
    static let single = 1
    static let empty = Problem("请选择一段非空文字，或直接追加全部随手记。")

    /// nil is an explicit request for all text. A failed selection must never
    /// expand to the whole draft, including when a UTF-16 range splits a glyph.
    static func extract(from text: String, range: NSRange?) throws -> String {
        try FocusJotPolicy.validate(text)
        let result: String
        if let range {
            try MarkdownPolicy.check(range, in: text)
            guard range.length > .zero, let indices = Range(range, in: text) else { throw empty }
            result = String(text[indices])
        } else {
            result = text
        }
        guard !result.clean.isEmpty else { throw empty }
        return result
    }
}

/// The worker may check the frozen source immediately before writing a
/// destination. No workspace or AppKit object crosses the actor boundary.
struct FocusJotSendProof: Sendable {
    fileprivate let store: FocusJotStore
    fileprivate let snapshot: FocusJotStore.Snapshot

    func checkDisk() throws {
        guard try store.load() == snapshot else { throw FocusJotPolicy.stale }
    }
}

@MainActor
final class FocusJotDraft: NSObject, ObservableObject, NSTextViewDelegate {
    private enum SaveState {
        case saved, queued, failed
        static let interval = Duration.milliseconds(200)
    }

    struct Preview: Identifiable {
        let id = UUID()
        let text: String
        fileprivate let proof: FocusJotSendProof
    }

    struct Discard {
        fileprivate let revision: UUID
        let pending: Bool
    }

    private let store: FocusJotStore
    private var snapshot: FocusJotStore.Snapshot?
    private var revision = UUID()
    private var saveWindow: Task<Void, Never>?
    private weak var editor: FocusJotTextView?
    @Published private(set) var text: String
    @Published private var saveState = SaveState.saved
    @Published private(set) var selection: NSRange?
    @Published private(set) var preview: Preview?
    @Published var issue: String?
    var pending: Bool { saveState != .saved }
    var saving: Bool { saveState == .queued }
    var needsRetry: Bool { saveState == .failed }
    var hasDraft: Bool { snapshot != nil || pending }

    init(home: URL, session: FocusSessionState) throws {
        let store = FocusJotStore(home: home, taskID: session.taskID, reviewIdentity: session.reviewIdentity)
        let snapshot = try store.load()
        self.store = store
        self.snapshot = snapshot
        text = snapshot?.text ?? String()
        super.init()
        if snapshot != nil { PlanArchivePolicy.log.info("Local focus jot restored") }
    }

    func belongs(to session: FocusSessionState, home: URL) -> Bool {
        store == FocusJotStore(home: home, taskID: session.taskID, reviewIdentity: session.reviewIdentity)
    }

    func edit(_ next: String) throws {
        try edit(next, coalescing: false)
    }

    private func edit(_ next: String, coalescing: Bool) throws {
        guard preview == nil else { throw FocusJotPolicy.stale }
        try FocusJotPolicy.validate(next)
        guard !text.utf8.elementsEqual(next.utf8) else {
            if !coalescing && saving { try retry() }
            return
        }
        text = next
        revision = UUID()
        saveState = .queued
        if !coalescing { try retry() }
        else if saveWindow == nil { try saveNativeInput() }
    }

    /// Save the first keystroke immediately. Subsequent edits share one
    /// deadline so continuous typing cannot postpone publication indefinitely.
    private func saveNativeInput() throws {
        try retry()
        // Charge main-actor queue time to this window. If the actor was
        // unavailable for the full interval, publish as soon as it resumes.
        let deadline = ContinuousClock.now.advanced(by: SaveState.interval)
        saveWindow = Task { [weak self] in
            if ContinuousClock.now < deadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.saveWindow = nil
            guard self.saving else { return }
            do { try self.saveNativeInput() }
            catch { self.explain(error) }
        }
    }

    func retry() throws {
        saveWindow?.cancel()
        saveWindow = nil
        guard pending else { return }
        do { snapshot = try store.save(text, replacing: snapshot) }
        catch {
            saveState = .failed
            throw error
        }
        saveState = .saved
        issue = nil
    }

    private func checkEditor() throws {
        guard let editor else { return }
        guard !editor.composing, editor.string.utf8.elementsEqual(text.utf8) else {
            throw MarkdownPolicy.composition
        }
    }

    func prepareToLeave() throws {
        try checkEditor()
        try retry()
    }

    var discardRequest: Discard { Discard(revision: revision, pending: pending) }

    func discard(_ request: Discard, in model: Workspace, version: UUID, orphaned: Bool = false) throws {
        try checkEditor()
        guard let session = model.focusSession, session.jot === self, belongs(to: session, home: model.files.home),
              request.revision == revision, request.pending == pending, !saving,
              preview == nil, hasDraft else { throw FocusJotPolicy.stale }
        // On a conflict the user can abandon only the in-memory edit. Never
        // infer permission to discard the concurrent writer's saved version.
        if !pending, let snapshot {
            guard model.plans.reportHome == store.home, (session.liveTask(in: model.plans) == nil) == orphaned
            else { throw FocusJotPolicy.stale }
            try model.plans.checkRevision(version)
            try store.discard(snapshot, verify: model.plans.reviewRevisionCheck())
        }
        saveWindow?.cancel()
        saveWindow = nil
        editor?.delegate = nil
        editor = nil
        snapshot = nil
        saveState = .saved
        text = String()
        revision = UUID()
        issue = nil
    }

    func beginPreview(selectedOnly: Bool) throws -> Preview {
        try checkEditor()
        if saving { try retry() }
        guard !pending, preview == nil, let snapshot else { throw FocusJotPolicy.stale }
        let range: NSRange?
        if selectedOnly {
            guard let editor, let selection, editor.selectedRanges.count == FocusJotSelection.single,
                  editor.selectedRange() == selection else { throw MarkdownPolicy.stale }
            range = selection
        } else { range = nil }
        let value = try FocusJotSelection.extract(from: text, range: range)
        let proof = FocusJotSendProof(store: store, snapshot: snapshot)
        try proof.checkDisk()
        let result = Preview(text: value, proof: proof)
        preview = result
        issue = nil
        return result
    }

    func sendProof(_ value: String) throws -> FocusJotSendProof {
        try checkEditor()
        guard let preview, !pending, preview.text.utf8.elementsEqual(value.utf8),
              snapshot == preview.proof.snapshot else { throw FocusJotPolicy.stale }
        try preview.proof.checkDisk()
        return preview.proof
    }

    func checkSend(_ value: String) throws { _ = try sendProof(value) }
    func endPreview() { preview = nil }

    func explain(_ error: Error) {
        issue = (error as? Problem)?.message ?? FocusJotPolicy.unavailable.message
        PlanArchivePolicy.log.warning("Focus jot operation rejected, contents retained")
    }

    func attach(_ view: FocusJotTextView) {
        editor = view
        view.string = text
        view.delegate = self
        view.finishComposition = { [weak self, weak view] in
            guard let self, let view, view === self.editor else { return }
            self.commit(view, coalescing: false)
        }
    }

    func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString value: String?) -> Bool {
        guard let editor, view === editor, preview == nil, view.isEditable else { return false }
        guard let value else { return true }
        do {
            try FocusJotPolicy.validate(value)
            guard !editor.composing else { return true }
            try MarkdownPolicy.check(range, in: view.string)
            try FocusJotPolicy.validate((view.string as NSString).replacingCharacters(in: range, with: value))
            return true
        } catch {
            explain(error)
            return false
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let editor, notification.object as? NSTextView === editor else { return }
        let range = editor.selectedRange()
        selection = !editor.composing && editor.selectedRanges.count == FocusJotSelection.single &&
            range.length > .zero ? range : nil
    }

    func textDidChange(_ notification: Notification) {
        guard let editor, notification.object as? NSTextView === editor else { return }
        commit(editor, coalescing: true)
    }

    private func commit(_ view: FocusJotTextView, coalescing: Bool) {
        guard !view.composing else { return }
        do { try edit(view.string, coalescing: coalescing) }
        catch {
            // An invalid paste is rejected. A valid edit that failed to save
            // stays in the session, including after the view is unmounted.
            if !view.string.utf8.elementsEqual(text.utf8) {
                view.string = text
                view.undoManager?.removeAllActions()
            }
            explain(error)
        }
    }
}

final class FocusJotTextView: NSTextView {
    private let history = UndoManager()
    private var updatingMark = false
    var finishComposition: (() -> Void)?
    override var undoManager: UndoManager? { history }
    var composing: Bool { updatingMark || hasMarkedText() }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        updatingMark = true
        defer { updatingMark = false }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func unmarkText() {
        super.unmarkText()
        finishComposition?()
    }
}

extension Workspace {
    func protectFocusJot(_ session: FocusSessionState) -> Bool {
        guard let draft = session.jot else { return true }
        do {
            guard draft.belongs(to: session, home: files.home) else { throw FocusJotPolicy.stale }
            try draft.prepareToLeave()
            return true
        } catch {
            draft.explain(error)
            session.collapsed = false
            session.message = FocusJotUI.blocked
            return false
        }
    }
}
