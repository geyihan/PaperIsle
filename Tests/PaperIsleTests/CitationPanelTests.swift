import Foundation
import SwiftUI
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
enum CitationFixture {
    static func run(mounted: Bool = false, _ action: (Workspace, Entry, Entry) async throws -> Void) async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        let root = mounted ? home.appending(path: "shared", directoryHint: .isDirectory) : files.myLibrary
        let initial = try LibraryStore.create(at: root, name: "本机核对测试", hierarchical: true)
        let original = Document(title: "原稿", body: "当前文字\n新的第二段")
        let source = EntryKey(library: initial.id, document: original.id)
        let library = try LibraryStore.save(original, in: initial)
        let body = (1...2).map { index in
            "〔\(index)〕 文档 1 · 原稿 · 笔记正文 · 第 \(index) 行 · [在纸屿中打开](\(source.link))\n\n> 旧引文\(index)"
        }.joined(separator: "\n\n")
        let note = Document(title: "核对专题", body: body)
        let next = try LibraryStore.save(note, in: library)
        let other = Document(title: "另一份笔记", body: body)
        _ = try LibraryStore.save(other, in: next)
        var state = LocalState(examples: false)
        if mounted { state.mounts = [Shelf(library: initial, mode: .editor).mount] }
        var extensions = ExtensionPreferences()
        extensions.set(.omniFocus, enabled: false)
        state.extensions = extensions
        try state.save(to: files.settings)
        let model = Workspace(files: files)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        model.refresh()
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while model.inProgress || model.busySearching || model.indexStatus == .working || model.recognition.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.errorMessage == nil && !model.omniEnabled)
        let entry = try #require(model.materialEntry(EntryKey(library: library.id, document: note.id)))
        try await action(model, entry, #require(model.materialEntry(source)))
    }

    static func settle(_ session: CitationPanelSession, _ model: Workspace) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.busy || model.busySearching {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
@Suite("核对引文面板", .serialized)
struct CitationPanelTests {
    @Test func scanCheckAndPreviewStayLocal() async throws {
        try await CitationFixture.run { model, note, _ in
            let order = model.results.map(\.id)
            let session = CitationPanelSession()
            model.showCitationReview()
            #expect(model.panel?.id == CitationUI.panelID && !model.canReviewCitations)
            session.start(model)
            try await CitationFixture.settle(session, model)
            let findings = try #require(session.report?.findings)
            try #require(findings.count == 4)
            let picked = try #require(findings.first { $0.id.note == note.id })
            let other = try #require(findings.first { $0.id.note != note.id })
            session.mark(picked.id, included: true, in: model)
            session.mark(other.id, included: true, in: model)
            #expect(session.chosen == [picked.id] && !session.allows(other))
            session.prepare(model)
            try await CitationFixture.settle(session, model)
            let preview = try #require(session.preview)
            #expect(preview.changes.count == 1 && preview.body.contains("当前文字") && preview.body.contains("旧引文2"))
            session.returnToReport(model)
            #expect(session.preview == nil && session.chosen == [picked.id])
            session.mark(picked.id, included: false, in: model)
            #expect(session.chosen.isEmpty && session.allows(other))
            let current = try LibraryStore.load(at: note.library.root)
            #expect(current.revision == note.library.revision && model.activeEditorID == nil)
            #expect(model.results.map(\.id) == order && model.checked.isEmpty)
        }
    }

    @Test func cancellationRefreshAndChangingChecksDiscardResults() async throws {
        try await CitationFixture.run { model, note, source in
            let session = CitationPanelSession()
            model.checked = [note.id]
            model.showCitationReview()
            session.start(model)
            session.clear()
            await Task.yield()
            #expect(session.report == nil && !session.busy && session.stamp == nil)
            session.start(model)
            model.checked = [source.id]
            try await CitationFixture.settle(session, model)
            #expect(session.report == nil && session.issue == CitationUI.stale)
            session.start(model)
            try await CitationFixture.settle(session, model)
            #expect(session.report?.inspected == 1 && session.report?.findings.isEmpty == true)
            model.checked = [note.id]
            session.start(model)
            try await CitationFixture.settle(session, model)
            let picked = try #require(session.report?.findings.first)
            session.mark(picked.id, included: true, in: model)
            session.prepare(model)
            model.search()
            try await CitationFixture.settle(session, model)
            #expect(session.preview == nil && session.report == nil && session.chosen.isEmpty)
            #expect(session.issue == CitationUI.stale)
            #expect(model.checked == [note.id])
        }
    }

    @Test func otherPanelsAndOutOfScopeKeysNeverBroadenSelection() async throws {
        try await CitationFixture.run { model, note, _ in
            let session = CitationPanelSession()
            model.showCitationReview()
            model.checked = [EntryKey(library: note.library.id, document: UUID())]
            session.start(model)
            try await CitationFixture.settle(session, model)
            #expect(session.report == nil && session.issue == CitationUI.failed)
            model.checked = [note.id]
            session.start(model)
            model.panel = .advancedSearch
            try await CitationFixture.settle(session, model)
            #expect(session.report == nil && session.issue == CitationUI.stale)
            session.start(model)
            #expect(session.issue == CitationUI.unavailable && !session.busy)
        }
    }

    @Test func fitsBothAppearancesForEmptyResultsAndPreview() async throws {
        try await CitationFixture.run { model, note, source in
            model.showCitationReview()
            enum Screen { case empty, findings, preview }
            for appearance in [ColorScheme.light, .dark] {
                for size in [CGSize(width: CitationUI.minimumWidth, height: CitationUI.minimumHeight),
                             CGSize(width: CitationUI.width, height: CitationUI.height)] {
                    for screen in [Screen.empty, .findings, .preview] {
                        // Removing a host cancels its presentation. Never share
                        // a session between two independently mounted sheets.
                        let session = CitationPanelSession()
                        model.checked = [screen == .empty ? source.id : note.id]
                        session.start(model)
                        try await CitationFixture.settle(session, model)
                        let report = try #require(session.report)
                        #expect(report.findings.isEmpty == (screen == .empty))
                        if screen == .preview {
                            let first = try #require(report.findings.first)
                            session.mark(first.id, included: true, in: model)
                            session.prepare(model)
                            try await CitationFixture.settle(session, model)
                            try #require(session.preview != nil)
                        }
                        let sheet = CitationReviewSheet(model: model, session: session)
                        let host = NSHostingView(rootView: sheet.environment(\.colorScheme, appearance)
                            .frame(width: size.width, height: size.height))
                        host.layoutSubtreeIfNeeded()
                        #expect(host.fittingSize == size)
                    }
                }
            }
        }
    }
}

@MainActor
@Suite(.serialized)
struct MaintenanceTests {
    @Test func retainedVersionSurvivesRestartAndCanBeRevoked() async throws {
        try await CitationFixture.run { model, _, _ in
            model.showCitationReview()
            let session = CitationPanelSession()
            session.start(model)
            try await CitationFixture.settle(session, model)
            let picked = try #require(session.report?.findings.first)
            session.mark(picked.id, included: true, in: model)
            session.keep(picked.id, in: model)
            try await CitationFixture.settle(session, model)
            #expect(session.chosen.isEmpty)
            #expect(session.report?.receipt(picked) != nil)
            #expect(!session.allows(picked))
            let path = model.files.home.appending(path: MaintenancePolicy.file)
            let content = try String(contentsOf: path, encoding: .utf8)
            #expect(!content.contains(picked.link.citation.quote) && !content.contains(picked.link.note.entry.doc.title))
            session.start(model)
            try await CitationFixture.settle(session, model)
            let report = try #require(session.report)
            #expect(report.analysis.scanned == 0)
            #expect(report.receipt(picked) != nil)
            #expect(!MaintenanceSection.pending.includes(picked, kept: true))
            #expect(MaintenanceSection.handled.includes(picked, kept: true))
            var changed = report.analysis.cache
            changed.sourceVersions[picked.link.citation.source] = Data(repeating: 0, count: 32)
            let newKey = try #require(MaintenanceJournal.key(picked, cache: changed))
            #expect(report.journal.date(newKey) == nil)
            session.keep(picked.id, in: model)
            try await CitationFixture.settle(session, model)
            #expect(session.report?.receipt(picked) == nil && session.allows(picked))
        }
    }

    @Test func interruptedMountAndDamagedJournalNeverCertifyResults() async throws {
        try await CitationFixture.run { model, note, _ in
            let url = model.files.home.appending(path: MaintenancePolicy.file)
            let data = Data("malformed".utf8)
            try data.write(to: url)
            model.showCitationReview()
            model.markdownNotice("暂时离线", id: note.id.library)
            let session = CitationPanelSession()
            session.start(model)
            try await CitationFixture.settle(session, model)
            let report = try #require(session.report)
            #expect(report.journal.issue != nil)
            #expect(report.findings.allSatisfy { $0.state == .unavailable && !$0.canPropose })
            #expect(try Data(contentsOf: url) == data)
        }
    }
}
