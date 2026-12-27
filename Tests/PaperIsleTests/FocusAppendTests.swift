import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("专注随手记追加原文", .serialized)
struct FocusAppendTests {
    private typealias Preview = FocusAppendPreview
    private typealias Patch = FocusAppendPatch

    private enum Sample {
        static let title = "整理示例材料"
        static let remoteID = "appendSource"
        static let taskDraft = "尚未保存的任务备注"
        static let text = "  补记 Cafe\u{301}\r\n\t保留缩进  \n"
        static let changed = "另一窗口的新内容"
        static let paragraph = "\n\n"
        static let endings: [(original: String, text: String, separator: String, line: Int)] = [
            ("", text, "", 1),
            ("  原文 e\u{301}  ", text, paragraph, 3),
            ("原文\n", text, "\n", 3),
            ("原文\n\n", text, "", 3),
            ("原文\n\n\n", text, "", 4),
            ("首行\r\n次行", text, "\r\n\r\n", 4),
            ("首行\r\n次行\r\n", text, "\r\n", 4),
            ("首行\n次行\r\n末行", text, "\r\n\r\n", 5),
            ("甲\r", "\n乙", "\r\n", 3),
            ("甲\r\r", "\n乙", "\n", 3),
            ("待核对", "核对", paragraph, 3)
        ]
        static let maximum = String(repeating: "字", count: FocusJotPolicy.maxLength)
        static let full = String(repeating: "原", count: Policy.maxNote - maximum.count - paragraph.count)
        static let invalid = ["", " \t\r\n", "非法\0字符", maximum + "字"]
        static let invalidOriginals = [full + "原", "原文\0"]
        static let repeatedParagraph = title + paragraph + text + paragraph + changed
        static let timeout = Duration.seconds(12), poll = Duration.milliseconds(10)
    }

    @Test func previewPreservesOriginalAndInsertedBytesAndCountsCRLFOnce() throws {
        for sample in Sample.endings {
            let patch = try Patch(original: sample.original, text: sample.text)
            let insertion = sample.separator + sample.text
            #expect(patch.separator == sample.separator && patch.line == sample.line)
            #expect(patch.insertion.utf8.elementsEqual(insertion.utf8))
            #expect(patch.body.utf8.elementsEqual((sample.original + insertion).utf8))
            #expect(throws: Problem.self) { try Patch(original: patch.body, text: sample.text) }
        }
        #expect(throws: Problem.self) { try Patch(original: Sample.repeatedParagraph, text: Sample.text) }
    }

    @Test func noteAndResultLimitsIncludeTheSeparatorAndNeverTruncate() throws {
        let patch = try Patch(original: Sample.full, text: Sample.maximum)
        #expect(patch.body.count == Policy.maxNote)
        for text in Sample.invalid {
            #expect(throws: Problem.self) { try Patch(original: Sample.title, text: text) }
        }
        for original in Sample.invalidOriginals {
            #expect(throws: Problem.self) { try Patch(original: original, text: Sample.maximum) }
        }
    }

    private func isolated(mounted: Bool = false, remote: Bool = false,
                          _ run: (Workspace, FocusMaterialTarget, Entry) async throws -> Void) async throws {
        try await CitationFixture.run(mounted: mounted) { model, note, primary in
            let item: PlanItem
            if remote {
                // Manual refresh only. Install the synthetic snapshot and local
                // receipt directly without invoking an external reader.
                try #require(model.extensions.refresh == .manual && !model.extensions.background)
                try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
                let fixture = ActionFixture.item(Sample.remoteID)
                let row = OmniPlanRecord(id: Sample.remoteID, title: Sample.title, project: fixture.project,
                                         tags: [], planned: nil, due: nil, completed: nil, status: .open)
                try model.plans.mergeSnapshot(.init(items: [row], catalog: ActionFixture.catalog([fixture])), links: [])
                let task = try #require(model.plans.items.first)
                item = try model.plans.attachDocument(task, to: note, version: model.plans.generation)
            } else {
                var task = PlanItem(title: Sample.title, key: primary.id)
                try task.appendMaterials([.init(key: note.id, anchor: nil)])
                try model.plans.save(task, replacing: nil)
                item = try #require(model.plans.items.first { $0.id == task.id })
            }
            let session = FocusSessionState(item: item, returnFilter: PlanFilter(scope: .day))
            session.noteDraft = Sample.taskDraft
            session.elapsedSeconds = FocusTimerMath.secondsPerMinute
            let checkpoint = session.checkpoint()
            model.installFocus(session)
            defer { model.endFocusSession(reopenPlanner: false) }
            let jot = try FocusJotDraft(home: model.files.home, session: session)
            session.jot = jot
            try jot.edit(Sample.text)
            _ = try jot.beginPreview(selectedOnly: false)
            defer { jot.endPreview() }
            try await run(model, FocusMaterialTarget(model: model, session: session, item: item), note)
            #expect(session.checkpoint() == checkpoint && !session.running)
            #expect(jot.text.utf8.elementsEqual(Sample.text.utf8))
        }
    }

    @Test func onlyLinkedDocumentsAreEligibleEvenWithIdenticalBodies() async throws {
        try await isolated { model, target, note in
            let entries = try await Preview.destinations(in: model, target: target)
            #expect(entries.map(\.id) == target.item.documentKeys)
            let twin = try #require(note.library.documents.first {
                $0.id != note.doc.id && $0.body == note.doc.body
            })
            let other = Entry(library: note.library, mode: note.mode, doc: twin)
            await #expect(throws: Problem.self) {
                try await Preview(model: model, target: target, entry: other, text: Sample.text)
            }
            #expect(try LibraryStore.load(at: note.library.root).revision == note.library.revision)
        }
    }

    @Test func confirmExactlyOncePreservesTaskOtherDocumentsAndPriorEdition() async throws {
        try await isolated { model, target, note in
            let home = model.files.home, library = note.library
            let preview = try await Preview(model: model, target: target, entry: note, text: Sample.text)
            let expected = note.doc.body + Sample.paragraph + Sample.text
            #expect(preview.patch.body.utf8.elementsEqual(expected.utf8))
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
            #expect(try DocumentHistory.list(note.id, at: home).records.isEmpty)

            try await preview.save(in: model)
            let entry = try #require(model.materialEntry(note.id))
            #expect(entry.doc.body.utf8.elementsEqual(expected.utf8))
            #expect(entry.library.revision != library.revision)
            await #expect(throws: (any Error).self) { try await preview.save(in: model) }
            await #expect(throws: Problem.self) {
                try await Preview(model: model, target: target, entry: entry, text: Sample.text)
            }
            let disk = try LibraryStore.load(at: library.root)
            let saved = try #require(disk.documents.first { $0.id == note.doc.id })
            #expect(disk.revision == entry.library.revision && saved.body.utf8.elementsEqual(expected.utf8))
            #expect(disk.documents.filter { $0.id != saved.id } == library.documents.filter { $0.id != saved.id })
            let records = try DocumentHistory.list(note.id, at: home).records
            let record = try #require(records.first)
            #expect(records == [record])
            let old = try DocumentHistory.preview(record, for: note.id, at: home)
            #expect(old.body.utf8.elementsEqual(note.doc.body.utf8))
            try model.plans.checkRevision(target.version)
            #expect(model.plans.items == [target.item] && model.focusSession?.id == target.sessionID)
        }
    }

    @Test func cancelledConfirmationDoesNotPublish() async throws {
        try await isolated { model, target, note in
            let preview = try await Preview(model: model, target: target, entry: note, text: Sample.text)
            let save = Task { @MainActor in try await preview.save(in: model) }
            save.cancel()
            await #expect(throws: CancellationError.self) { try await save.value }
            #expect(try LibraryStore.load(at: note.library.root).revision == note.library.revision)
            #expect(try DocumentHistory.list(note.id, at: model.files.home).records.isEmpty)
        }
    }

    @Test("旧确认不可沿用重新选中的相同文字", arguments: [false, true])
    func replacedSelection(editAndRestore: Bool) async throws {
        try await isolated { model, target, note in
            let jot = try #require(model.focusSession?.jot)
            let original = try #require(jot.preview)
            let preview = try await Preview(model: model, target: target, entry: note, text: original.text)
            jot.endPreview()
            if editAndRestore {
                try jot.edit(Sample.changed)
                try jot.edit(original.text)
            }
            let next = try jot.beginPreview(selectedOnly: false)
            try #require(next.id != original.id && next.text.utf8.elementsEqual(original.text.utf8))
            await #expect(throws: Problem.self) { try await preview.save(in: model) }
            #expect(try LibraryStore.load(at: note.library.root).revision == note.library.revision)
            #expect(try DocumentHistory.list(note.id, at: model.files.home).records.isEmpty)
            try jot.checkSend(next.text)
        }
    }

    @Test func previewRequiresTheActiveSelection() async throws {
        try await isolated { model, target, note in
            await #expect(throws: Problem.self) {
                try await Preview(model: model, target: target, entry: note, text: Sample.changed)
            }
            model.focusSession?.jot?.endPreview()
            await #expect(throws: Problem.self) {
                try await Preview(model: model, target: target, entry: note, text: Sample.text)
            }
            let disk = try LibraryStore.load(at: note.library.root)
            let history = try DocumentHistory.list(note.id, at: model.files.home)
            #expect(disk.revision == note.library.revision)
            #expect(history.records.isEmpty)
        }
    }

    enum DisplayChange: CaseIterable, Sendable {
        case externalRemoval, externalReadOnly, externalPlan, externalLink
    }

    @Test(arguments: DisplayChange.allCases)
    func visibleLabelsAndBodyExpireWithoutWorkspaceRefresh(_ change: DisplayChange) async throws {
        try await isolated(mounted: true, remote: change == .externalLink) { model, target, note in
            let panel = FocusAppendSelection(model: model, target: target)
            let watch = Task { @MainActor in try await panel.monitor(in: model) }
            defer { watch.cancel() }
            try await panel.load(in: model)
            try await panel.select(note.id, text: Sample.text, in: model)
            try #require(panel.current(in: model) && panel.selected == note.id)
            try #require(panel.preview?.source.body == note.doc.body && !panel.entries.isEmpty)
            switch change {
            case .externalLink:
                let external = TaskLinkStore(home: model.files.home)
                let link = try #require(external.items.first { $0.key == note.id })
                try external.remove(id: link.id)
                try #require(model.taskLinks.items.contains(link))
            case .externalPlan:
                try PlanStore(home: model.files.home).save(PlanItem(title: Sample.changed), replacing: nil)
            case .externalRemoval, .externalReadOnly:
                var settings = try LocalState.read(from: model.files.settings)
                let index = try #require(settings.mounts.firstIndex { $0.id == note.id.library })
                if change == .externalRemoval {
                    settings.mounts.remove(at: index)
                    settings.baselines = nil
                } else {
                    settings.mounts[index].mode = .readOnly
                }
                try settings.save(to: model.files.settings)
            }
            let deadline = ContinuousClock.now.advanced(by: Sample.timeout)
            while !panel.expired {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: Sample.poll)
            }
            await #expect(throws: (any Error).self) { try await watch.value }
            #expect(model.materialEntry(note.id)?.mode == .editor && model.plans.generation == target.version)
            #expect(panel.entries.isEmpty && panel.selected == nil && panel.preview == nil)
            await #expect(throws: Problem.self) { try await panel.load(in: model) }
            #expect(try LibraryStore.load(at: note.library.root).revision == note.library.revision)
        }
    }

    @Test func lastPublicationCheckRejectsRevocationEvenBeforeMonitorDelivery() async throws {
        try await isolated(mounted: true) { model, target, note in
            let panel = FocusAppendSelection(model: model, target: target)
            try await panel.load(in: model)
            try await panel.select(note.id, text: Sample.text, in: model)
            let settings = try LocalState.read(from: model.files.settings)
            var revoked = settings
            revoked.mounts.removeAll()
            revoked.baselines = nil
            try revoked.save(to: model.files.settings)
            // The in-memory workspace and the worker's result are still old.
            try #require(panel.current(in: model) && panel.preview != nil)
            #expect(throws: Problem.self) { try panel.checkPublication(in: model) }
            #expect(panel.expired && panel.entries.isEmpty && panel.selected == nil && panel.preview == nil)
            try settings.save(to: model.files.settings)
            #expect(!panel.current(in: model))
            #expect(throws: Problem.self) { try panel.checkPublication(in: model) }
        }
    }

    enum Conflict: CaseIterable, Sendable {
        case newSession, editedTask, archivedPlan, changedDocument, changedJot, diskDraft, editor, revokedMount
    }

    @Test(arguments: Conflict.allCases)
    func changedContextAfterPreviewCannotWriteOrCreateHistory(_ conflict: Conflict) async throws {
        try await isolated(mounted: conflict == .revokedMount) { model, target, note in
            let home = model.files.home, library = note.library
            let preview = try await Preview(model: model, target: target, entry: note, text: Sample.text)
            let jot = FocusJotStore(home: home, taskID: target.item.id, reviewIdentity: target.item.reviewIdentity)
            switch conflict {
            case .newSession:
                model.installFocus(FocusSessionState(item: target.item, returnFilter: PlanFilter(scope: .day)))
            case .editedTask:
                var updated = target.item
                updated.note = Sample.changed
                try model.plans.save(updated, replacing: target.item)
            case .archivedPlan:
                try PlanStore(home: home).save(PlanItem(title: Sample.changed), replacing: nil)
                #expect(model.plans.generation == target.version)
            case .changedDocument:
                var edited = note.doc
                edited.body += Sample.changed
                _ = try LibraryStore.save(edited, in: library)
            case .changedJot:
                _ = try jot.save(Sample.changed, replacing: jot.load())
            case .diskDraft:
                var input = EditorInput(library: library, original: note.doc, files: [], recovered: nil, asCopy: false)
                input.body += Sample.changed
                let draft = try input.draft(id: UUID(), library: library, original: note.doc, existing: true)
                _ = try DraftStore.load(home: home).saving(draft)
                try #require(model.drafts?.items.isEmpty == true)
            case .editor:
                let tab = EditorSession(library: library, document: note.doc, files: [])
                model.tabState.open(tab)
                tab.input.body += Sample.changed
            case .revokedMount:
                let mount = try #require(model.shelves.first { $0.id == library.id }?.mount)
                try model.toggleWrite(mount)
                let current = try #require(model.materialEntry(note.id))
                try #require(current.mode == .readOnly)
                let entries = try await Preview.destinations(in: model, target: target)
                #expect(entries.isEmpty)
                await #expect(throws: Problem.self) {
                    try await Preview(model: model, target: target, entry: current, text: Sample.text)
                }
            }
            let baseline = try LibraryStore.load(at: library.root)
            let drafts = try DraftStore.load(home: home)
            let currentJot = try jot.load()
            let unchanged = PlanStore(home: home).reviewRevisionCheck()
            await #expect(throws: (any Error).self) { try await preview.save(in: model) }
            let disk = try LibraryStore.load(at: library.root)
            #expect(disk.revision == baseline.revision && disk.documents == baseline.documents)
            #expect(try DocumentHistory.list(note.id, at: home).records.isEmpty)
            #expect(try DraftStore.load(home: home).items == drafts.items)
            #expect(try jot.load() == currentJot)
            if conflict == .editor {
                #expect(model.editor(for: note.id)?.input.body == note.doc.body + Sample.changed)
            }
            try unchanged()
        }
    }
}
