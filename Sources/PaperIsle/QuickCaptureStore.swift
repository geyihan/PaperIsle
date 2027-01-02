import Foundation
import IsleCore
import OSLog

/// Capture operates independently of the foreground document and its library.
/// The only two destinations are a detached local draft and a new local task.
enum QuickCaptureStore {
    enum Kind: CaseIterable, Hashable, Sendable {
        case note, thought, task
    }

    private enum Rule {
        static let taskTitle = "任务名称"
        static let note = "快速捕获 · 笔记"
        static let thought = "快速捕获 · 想法"
        static let missing = Problem("请输入要保存的内容。")
        static let busy = Problem("计划正在编辑或同步，请稍后再保存。本次输入仍保留在捕获窗口。")
        static let unavailable = Problem("本机工作区尚未就绪，请稍后再保存。")
        static let titleBytes = Policy.maxName * DraftPolicy.scalarBytes
        static let tab: Character = "\t"
    }

    static func validate(_ text: String, as kind: Kind) throws {
        switch kind {
        case .note, .thought:
            try MarkdownPolicy.validate(text)
        case .task:
            try PlanPolicy.checkInput(text, Rule.taskTitle, limit: PlanPolicy.maxTitle)
        }
        guard !text.clean.isEmpty else { throw Rule.missing }
    }

    static func suggestion(_ text: String, at reference: Date = .now) -> NaturalDateMatch? {
        QuickCaptureTask.suggestion(text, at: reference)
    }

    @MainActor @discardableResult
    static func save(_ text: String, as kind: Kind, in model: Workspace,
                     applySuggestion: Bool? = nil, at reference: Date = .now) async throws -> UUID {
        try Task.checkCancellation()
        try validate(text, as: kind)
        guard !model.inProgress else { throw Rule.unavailable }
        switch kind {
        case .note, .thought:
            let name = kind == .note ? Rule.note : Rule.thought
            let record = try draft(text, name: name, home: model.files.home)
            try await model.replaceDraft(nil, with: record)
            DraftPolicy.log.info("Saved an unassigned local capture")
            return record.id
        case .task:
            try PlanPolicy.validateDate(reference)
            let zone = TimeZone.current
            let enabled = model.omniEnabled
            @MainActor func verify() throws {
                guard model.calendarWorkspaceReady, !model.inProgress else { throw Rule.unavailable }
                guard zone == .current, enabled == model.omniEnabled else { throw PlanArchivePolicy.stale }
                guard !model.editingPlan, !model.planner.homeDraft, !model.planner.homeDialog,
                      !model.omniWrites.busy, model.omniRefresh.reading == nil else { throw Rule.busy }
            }
            try verify()
            let store = model.plans
            // A blank local form avoids inheriting a project, tag or remote
            // destination from the open planner. The normal scope checks still run.
            let request = PlanCreationRequest(version: store.generation, day: nil)
            let form = PlanForm(PlanItem(title: text), choices: [])
            let creation = PlanCreationDraft(local: form, useOmni: false, clock: reference)
            var entry = try InlineTaskDraft(request: request, resolved: creation)
            entry.title = text
            if applySuggestion != false, let match = suggestion(text, at: reference), match.hasStructuredFields,
               applySuggestion == true || !match.requiresConfirmation {
                try entry.apply(match, now: reference)
            }
            let task = try await entry.saveLocalFromUI(store: store, enabled: enabled, verifyBeforeCommit: verify)
            PlanArchivePolicy.log.info("Saved a local task from quick capture")
            return task.id
        }
    }

    /// Existing draft archives require a library and document identity. A
    /// one-use identity in all three slots and the digest of the *draft file*
    /// keep these drafts disconnected from any mounted directory. No path or
    /// library is created. Even older builds can read the text and save a copy.
    private static func draft(_ text: String, name: String, home: URL) throws -> DraftRecord {
        let first = text.clean.prefix { !$0.isNewline && $0 != Rule.tab }
        let title = String(first.prefix(Policy.maxName)).clean
        let usable = !title.isEmpty && title.utf8.count <= Rule.titleBytes &&
            title.rangeOfCharacter(from: .controlCharacters) == nil
        return try detachedDraft(id: UUID(), name: name, title: usable ? title : name, body: text, home: home)
    }

    static func detachedDraft(id: UUID, name: String, title: String, body: String, home: URL,
                              updated: Date = .now) throws -> DraftRecord {
        let source = Library(id: id, name: name, revision: UUID(),
                             root: home.appending(path: DraftPolicy.file), documents: [])
        let original = Document(id: id, title: "", body: "")
        return try DraftRecord(id: id, library: source, original: original, existing: false, folderID: nil,
                               title: title, body: body, tags: "", attributes: [],
                               fileNames: [], removedNames: [], updated: updated)
    }

    static func isDetached(_ record: DraftRecord) -> Bool {
        !record.existing && record.folderID == nil && record.id == record.libraryID &&
        record.id == record.documentID && (record.libraryName == Rule.note || record.libraryName == Rule.thought ||
                                           MCPNoteDraft.isApproved(record))
    }
}
