import CryptoKit
import Foundation
import IsleCore
import OSLog

enum EditorRestorePolicy {
    static let schema = 1
    static let maxTabs = DraftPolicy.maxItems
    static let enabled = true
    static let label = "启动时恢复笔记标签"
    static let help = "正常关闭主窗口或退出后，恢复最多 \(maxTabs) 篇笔记的顺序和写作位置。关闭此选项不影响本机草稿。"
    static let partial = "部分标签未恢复。原文、权限或草稿可能已变化，未保存内容可在草稿箱核对。"
    static let capped = "已达到恢复上限，最多恢复 \(maxTabs) 篇笔记。其余草稿仍保留在本机。"
    static let damaged = "上次的标签记录无效，已返回知识库。文档与草稿未改动。"
}

/// References only. The library and the local draft archive remain the
/// exclusive sources of document content. No path from this record is opened.
struct EditorWorkspace: Codable, Equatable, Sendable {
    private typealias Rule = EditorRestorePolicy
    struct Item: Codable, Equatable, Sendable {
        let key: EntryKey
        let draft: UUID?
        let location: Data
        let bodyDigest: Data
        let position: EditorPosition?
        let pinned: Bool?

        private enum CodingKeys: CodingKey { case key, draft, location, bodyDigest, position, pinned }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            key = try values.decode(EntryKey.self, forKey: .key)
            draft = try values.decodeIfPresent(UUID.self, forKey: .draft)
            location = try values.decode(Data.self, forKey: .location)
            bodyDigest = try values.decode(Data.self, forKey: .bodyDigest)
            position = try? values.decode(EditorPosition.self, forKey: .position)
            pinned = try? values.decode(Bool.self, forKey: .pinned)
        }

        static func digest(_ body: String) -> Data { Data(SHA256.hash(data: Data(body.utf8))) }

        @MainActor
        init?(_ tab: EditorSession, library: Library, pinned: Bool = false) {
            guard !tab.isReadOnly, tab.key.library == library.id, tab.existing || tab.restorationDraft != nil,
                  !tab.existing || tab.openedRoot == library.root,
                  let path = DraftRecord.pathDigest(library.root) else { return nil }
            key = tab.key
            draft = tab.restorationDraft?.id
            location = path
            bodyDigest = Self.digest(tab.input.body)
            position = tab.markdown == nil ? tab.resumePosition : EditorPosition.capture(tab)
            self.pinned = pinned ? true : nil
        }

        @MainActor
        func resolve(in shelves: [Shelf], drafts: [DraftRecord]) -> EditorSession? {
            guard let library = shelves.first(where: { $0.id == key.library && $0.mode.writable })?.library,
                  DraftRecord.pathDigest(library.root) == location else { return nil }
            let original: Document
            let recovered: DraftRecord?
            if let draft {
                guard let record = drafts.first(where: { $0.id == draft }),
                      record.libraryID == key.library, record.documentID == key.document,
                      let base = record.original(in: library) else { return nil }
                original = base
                recovered = record
            } else {
                // A new draft might have appeared after closing this window.
                // Do not bypass the draft chooser or silently open a second writer.
                guard !drafts.contains(where: { $0.libraryID == key.library && $0.documentID == key.document }),
                      let saved = library.documents.first(where: { $0.id == key.document }) else { return nil }
                original = saved
                recovered = nil
            }
            let session = EditorSession(library: library, document: original, files: [], recovered: recovered)
            if Self.digest(session.input.body) == bodyDigest { session.resumePosition = position }
            return session
        }
    }

    private enum CodingKeys: CodingKey { case schema, enabled, items, selected, truncated }
    let schema = Rule.schema
    let enabled: Bool
    let items: [Item]
    let selected: EntryKey?
    let truncated: Bool
    let damaged: Bool

    private init(enabled: Bool, items: [Item] = [], selected: EntryKey? = nil,
                 truncated: Bool = false, damaged: Bool = false) {
        self.enabled = enabled
        self.items = items
        self.selected = selected
        self.truncated = truncated
        self.damaged = damaged
    }

    static let disabled = Self(enabled: false)

    // A broken optional workspace must never invalidate mounts, reading
    // history, or other preferences sharing the same local settings file.
    init(from decoder: Decoder) {
        do {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard try values.decode(Int.self, forKey: .schema) == Rule.schema else { throw DraftPolicy.invalid }
            let enabled = try values.decode(Bool.self, forKey: .enabled)
            guard enabled else { self = .disabled; return }
            let selected = try values.decodeIfPresent(EntryKey.self, forKey: .selected)
            let truncated = try values.decode(Bool.self, forKey: .truncated)
            var rows = try values.nestedUnkeyedContainer(forKey: .items)
            var result = [Item](), keys = Set<EntryKey>(), ids = Set<UUID>()
            while !rows.isAtEnd {
                guard result.count < Rule.maxTabs else { throw DraftPolicy.invalid }
                let row = try rows.decode(Item.self)
                guard keys.insert(row.key).inserted, row.location.count == SHA256.byteCount,
                      row.bodyDigest.count == SHA256.byteCount,
                      row.draft.map({ ids.insert($0).inserted }) != false else { throw DraftPolicy.invalid }
                result.append(row)
            }
            guard selected.map(keys.contains) != false else { throw DraftPolicy.invalid }
            self.init(enabled: enabled, items: result, selected: selected, truncated: truncated)
        } catch {
            self.init(enabled: Rule.enabled, damaged: true)
        }
    }

    @MainActor
    static func capture(_ state: EditorTabState, shelves: [Shelf]) -> Self? {
        let candidates = state.tabs.filter { !$0.isReadOnly && ($0.existing || $0.restorationDraft != nil) }
        // Preserve the relative order, including when the active tab is past the limit.
        let priority = candidates.filter { $0.id == state.selection } +
            candidates.filter { $0.restorationDraft != nil && $0.id != state.selection } +
            candidates.filter { $0.restorationDraft == nil && $0.id != state.selection }
        let kept = Set(priority.prefix(Rule.maxTabs).map(\.id))
        let items = candidates.compactMap { tab -> Item? in
            guard kept.contains(tab.id), let shelf = shelves.first(where: { $0.id == tab.key.library && $0.mode.writable })
            else { return nil }
            return Item(tab, library: shelf.library, pinned: state.pinned.contains(tab.id))
        }
        guard !items.isEmpty else { return nil }
        let selected = items.first { $0.key == state.active?.key }?.key
        return Self(enabled: true, items: items, selected: selected, truncated: priority.count > Rule.maxTabs)
    }

    @MainActor
    func restore(shelves: [Shelf], drafts: [DraftRecord]?) -> EditorTabState {
        var state = EditorTabState()
        guard enabled, !damaged, let drafts else { return state }
        for item in items {
            guard let session = item.resolve(in: shelves, drafts: drafts) else { continue }
            state.open(session)
            if item.pinned == true { state.togglePin(session.id) }
        }
        state.select(selected.flatMap { state.editor(for: $0)?.id })
        return state
    }
}

extension LocalState {
    var restoresEditors: Bool { writingTabs?.enabled ?? EditorRestorePolicy.enabled }
}

extension Workspace {
    func setRestoreEditors(_ value: Bool) {
        guard value != local.restoresEditors else { return }
        update { $0.writingTabs = value ? nil : .disabled }
    }

    /// Called before any tab is detached, after all pending drafts have settled.
    func rememberEditorTabs() {
        guard local.restoresEditors, editorTabs.contains(where: { !$0.isReadOnly }) else { return }
        var restorable = tabState
        if let session = libraryEditor {
            restorable.select(nil)
            if editors.libraryEditing?.temporary == true && !session.needsDecision && !session.pendingInput {
                restorable.remove(session)
            }
        }
        let snapshot = EditorWorkspace.capture(restorable, shelves: shelves)
        if snapshot != local.writingTabs { update { $0.writingTabs = snapshot } }
        guard local.writingTabs == snapshot else {
            Desktop.log.error("Could not record editor workspace, existing drafts preserved")
            return
        }
        Desktop.log.info("Recorded editor workspace, count \(snapshot?.items.count ?? .zero, privacy: .public)")
    }

    func restoreEditorTabs() {
        guard editorTabs.isEmpty, let saved = local.writingTabs, saved.enabled else { return }
        // Consume once. A later refresh or crash must not resurrect tabs that
        // the user closed individually in this session.
        update { $0.writingTabs = nil }
        let restored = saved.restore(shelves: shelves, drafts: drafts?.items)
        for session in restored.tabs { session.attach(to: self) }
        tabState = restored
        let skipped = saved.items.count - restored.tabs.count
        if saved.damaged { notify(EditorRestorePolicy.damaged) }
        else if skipped > .zero { notify(EditorRestorePolicy.partial) }
        else if saved.truncated { notify(EditorRestorePolicy.capped) }
        Desktop.log.info("Restored editor workspace, opened \(restored.tabs.count, privacy: .public), skipped \(skipped, privacy: .public)")
    }
}
