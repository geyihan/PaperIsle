import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("引用影响范围与身份")
struct CitationIndexTests {
    private func paragraph(_ key: EntryKey, _ text: String = "原文") -> String {
        "测试库 · [在纸屿中打开](\(key.link))\n\n> \(text)"
    }

    private func shelf(_ id: UUID, _ docs: [Document], mode: AccessMode = .local, revision: UUID = UUID(),
                       pending: [UUID: String] = [:], missing: Set<UUID> = [], root: URL? = nil) -> Shelf {
        let base = root ?? FileManager.default.temporaryDirectory.appending(path: id.uuidString)
        let library = Library(id: id, name: "同名", revision: revision, root: base, documents: docs,
                              pendingIdentities: pending, missingReferences: missing)
        return Shelf(library: library, mode: mode)
    }

    @Test func incrementalMatchesRebuildAfterEditsRemovalAndScopeChange() throws {
        let id = UUID()
        var source = Document(title: "来源", body: "原文", tags: ["可见"])
        let key = EntryKey(library: id, document: source.id)
        var owner = Document(title: "笔记", body: paragraph(key), tags: ["可见"])
        let spare = Document(title: "无关", body: "普通笔记")
        func run(_ docs: [Document], prior: CitationCache = .init(), mode: AccessMode = .local,
                 filter: LibraryFilter = .init()) throws -> CitationAnalysis {
            let selection = SemanticSelection(shelves: [shelf(id, docs, mode: mode)], state: .init(),
                                              scope: .all, filter: filter)
            let next = try CitationAnalysis(selection: selection, prior: prior)
            let full = try CitationReview.run(CitationIndex(selection: selection))
            #expect(next.findings.map(\.state) == full.map(\.state))
            #expect(next.findings.map(\.id) == full.map(\.id))
            #expect(next.findings.map(\.passage) == full.map(\.passage))
            return next
        }
        let first = try run([owner, source, spare])
        #expect(first.scanned == 3)
        let warm = try run([owner, source, spare], prior: first.cache)
        #expect(warm.scanned == 0 && warm.cache.reused == 1)
        source.body = "另一个版本"
        let changed = try run([owner, source, spare], prior: warm.cache)
        #expect(changed.changedSources == [key])
        #expect(changed.scanned == 1 && changed.cache.reused == 0)
        owner.body = paragraph(key, "另一个版本")
        let refreshed = try run([owner, source, spare], prior: changed.cache)
        #expect(refreshed.scanned == 1 && refreshed.findings.first?.state == .matched)
        let removed = try run([owner, spare], prior: refreshed.cache)
        #expect(removed.findings.first?.state == .unavailable && removed.cache.sources.isEmpty)
        source.tags = []
        let hidden = try run([owner, source, spare], prior: refreshed.cache, filter: .init(tag: "可见"))
        #expect(hidden.cache.notes.count == 1 && hidden.cache.sources.isEmpty)
        let locked = try run([owner, source, spare], prior: refreshed.cache, mode: .readOnly)
        #expect(locked.scanned == 3 && locked.findings.first?.link.canEditNote == false)
    }

    @Test func cacheBudgetAccountsForUnselectedAttachmentText() throws {
        let file = Source(id: UUID(), name: "资料.txt", digest: "demo",
                          segments: [Segment(locator: "正文", text: "附加内容")])
        let doc = Document(title: "来源", body: "正文", sources: [file])
        let entry = Entry(library: shelf(UUID(), [doc]).library, mode: .local, doc: doc)
        var budget = doc.body.utf8.count
        let skipped = try CitationCache.sourceVersion(entry, budget: &budget)
        #expect(skipped == nil && budget == doc.body.utf8.count)
        budget += file.segments[0].text.utf8.count + file.segments[0].locator.utf8.count
        let digest = try CitationCache.sourceVersion(entry, budget: &budget)
        #expect(digest != nil && budget == 0)
    }

    @Test func decisionIsBoundToOwnerMountAndPermission() throws {
        let id = UUID(), ownerID = UUID()
        let source = Document(title: "原文", body: "变更")
        let owner = Document(title: "摘录", body: paragraph(EntryKey(library: id, document: source.id)))
        func key(_ mode: AccessMode, _ root: URL? = nil) throws -> Data {
            let scope = SemanticSelection(shelves: [shelf(id, [source]), shelf(ownerID, [owner], mode: mode, root: root)],
                                          state: .init(), scope: .all)
            let analysis = try CitationAnalysis(selection: scope, prior: .init())
            let finding = try #require(analysis.findings.first)
            return try #require(MaintenanceJournal.key(finding, cache: analysis.cache))
        }
        let original = try key(.local)
        #expect(try key(.local) == original)
        #expect(try key(.readOnly) != original)
        #expect(try key(.local, FileManager.default.temporaryDirectory) != original)
    }

    @Test func sameNameAndIDAcrossLibrariesUseCompositeKey() throws {
        let local = UUID(), remote = UUID(), identifier = UUID()
        let source = EntryKey(library: remote, document: identifier)
        let first = Document(id: identifier, title: "同名", body: "另一份")
        let second = Document(id: identifier, title: "同名", body: "原文")
        let note = Document(title: "摘录", body: paragraph(source) + "\n\n" + paragraph(source, "再引"))
        let other = Document(title: "未选择", body: paragraph(source))
        let selected = EntryKey(library: local, document: note.id)
        let shelves = [shelf(local, [first, note, other]), shelf(remote, [second], mode: .readOnly)]
        let selection = SemanticSelection(shelves: shelves, state: .init(), scope: .all)
        let index = try CitationIndex(selection: selection, checked: [selected])
        #expect(index.inspected == 1)
        #expect(index.references(to: source).map(\.citation.quote) == ["原文", "再引"])
        #expect(index.references(to: EntryKey(library: local, document: identifier)).isEmpty)
        #expect(Set(index.links.map(\.id)).count == 2)
        let firstLink = try #require(index.links.first)
        #expect(firstLink.canEditNote)
        guard case .available(let document) = firstLink.resolution else { Issue.record("来源应可读"); return }
        #expect(document.entry.doc.body == second.body)
        #expect(document.entry.mode == .readOnly)
        #expect(try CitationIndex(selection: selection).references(to: source).count == 3)
    }

    @Test func unavailableUnstableAndFilteredSourcesStayDistinct() throws {
        let local = UUID(), remote = UUID(), owner = UUID()
        let absent = EntryKey(library: remote, document: UUID())
        let missing = EntryKey(library: local, document: UUID())
        let hidden = Document(title: "未选入", body: "不扫描")
        let pending = Document(title: "身份变化", body: "不稳定", tags: ["选中"])
        let keys = [absent, missing, EntryKey(library: local, document: hidden.id),
                    EntryKey(library: local, document: pending.id), EntryKey(library: local, document: owner)]
        let body = keys.map { paragraph($0) }.joined(separator: "\n\n")
        let note = Document(id: owner, title: "摘录", body: body, tags: ["选中"])
        let item = shelf(local, [note, hidden, pending], mode: .readOnly, pending: [pending.id: "changed.md"])
        let selection = SemanticSelection(shelves: [item], state: .init(), scope: .all, filter: .init(tag: "选中"))
        let index = try CitationIndex(selection: selection)
        try #require(index.links.count == keys.count)
        guard case .unmounted = index.links[0].resolution, case .missing = index.links[1].resolution,
              case .outsideScope = index.links[2].resolution, case .unstable = index.links[3].resolution,
              case .selfReference = index.links[4].resolution else { Issue.record("引用状态混淆"); return }
        let writable = index.links.contains(where: \.canEditNote)
        #expect(!writable)
        #expect(throws: Problem.self) { try CitationIndex(selection: selection, checked: [keys[2], keys[4]]) }
        #expect(throws: Problem.self) { try CitationIndex(selection: selection, checked: []) }
    }

    @Test func rejectsDuplicateMountsDocumentsAndInvalidFolders() throws {
        let id = UUID()
        let note = Document(title: "记录", body: "")
        let one = shelf(id, [note])
        let duplicate = shelf(id, [note, note])
        for selection in [SemanticSelection(shelves: [one, one], state: .init(), scope: .all),
                          SemanticSelection(shelves: [duplicate], state: .init(), scope: .all),
                          SemanticSelection(shelves: [one], state: .init(), scope: .folder(id, UUID()))] {
            #expect(throws: Problem.self) { try CitationIndex(selection: selection) }
        }
    }

    @Test func revisionPathPermissionAndRawByteChangesInvalidate() {
        let id = UUID(), revision = UUID()
        let doc = Document(title: "原稿", body: "é")
        let original = shelf(id, [doc], revision: revision)
        func entry(_ item: Shelf, _ value: Document) -> Entry { Entry(library: item.library, mode: item.mode, doc: value) }
        let frozen = CitationDocument(entry: entry(original, doc))
        #expect(frozen.matches(entry(original, doc)))
        var changed = doc
        changed.body = "e\u{301}"
        #expect(doc == changed)
        #expect(!frozen.matches(entry(shelf(id, [changed], revision: revision), changed)))
        for replacement in [shelf(id, [doc]), shelf(id, [doc], mode: .readOnly, revision: revision),
                            shelf(id, [doc], revision: revision, missing: [doc.id]),
                            shelf(id, [doc], revision: revision, pending: [doc.id: "moved.md"]),
                            shelf(id, [doc], revision: revision, root: FileManager.default.temporaryDirectory)] {
            #expect(!frozen.matches(entry(replacement, doc)))
        }
    }

    @Test func validatesExactAttachmentBytesEvenWithSameMetadata() {
        let library = UUID(), revision = UUID(), source = UUID()
        func attachment(_ text: String) -> Source {
            Source(id: source, name: "资料.pdf", digest: "demo", segments: [.init(locator: "第 1 页", text: text)])
        }
        let original = Document(title: "原稿", body: "文字", sources: [attachment("é")])
        var changed = original
        changed.sources = [attachment("e\u{301}")]
        func entry(_ doc: Document) -> Entry {
            Entry(library: shelf(library, [doc], revision: revision).library, mode: .local, doc: doc)
        }
        #expect(original == changed)
        let saved = CitationDocument(entry: entry(original))
        #expect(saved.matches(entry(original)))
        #expect(!saved.matches(entry(changed)))
    }

    @Test func checkedNoteRestrictsScanAndCancellationPropagates() async throws {
        let id = UUID()
        let source = Document(title: "原文", body: "资料")
        let note = Document(title: "摘录", body: paragraph(EntryKey(library: id, document: source.id)))
        let filler = (0..<(Policy.maxTopics - 2)).map { Document(title: "记录\($0)", body: "普通笔记") }
        let selection = SemanticSelection(shelves: [shelf(id, [source] + filler + [note])], state: .init(), scope: .all)
        let subset = try CitationIndex(selection: selection, checked: [EntryKey(library: id, document: note.id)])
        #expect(subset.inspected == 1 && subset.links.count == 1)
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CitationIndex(selection: selection)
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }

    @Test func overBudgetFailsWithoutPartialResults() throws {
        let id = UUID()
        let line = paragraph(EntryKey(library: id, document: UUID())) + "\n\n"
        let repeats = Policy.maxNote / line.count
        let body = String(repeating: line, count: repeats)
        let docs = (0...(CitationPolicy.maxCitations / repeats)).map { Document(title: "测试\($0)", body: body) }
        let selection = SemanticSelection(shelves: [shelf(id, docs)], state: .init(), scope: .all)
        #expect(throws: Problem.self) { try CitationIndex(selection: selection) }
    }
}
