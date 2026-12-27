import Foundation
import SwiftUI
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("本机相似文档与回到原文")
struct SemanticDestinationTests {
    private static let offline: @Sendable () -> SemanticEncoder = {
        SemanticEncoder(detect: { _ in nil }, load: { _ in nil })
    }

    private func settle(_ session: SemanticPanelSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while session.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func rejectContextMenuFromPreviousRevision() async throws {
        try await SOPFixture.run { model, entry in
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            let prior = Library(id: entry.library.id, name: entry.library.name, revision: UUID(),
                                root: entry.library.root, documents: [entry.doc])
            let obsolete = Entry(library: prior, mode: entry.mode, doc: entry.doc)
            model.beginSimilarity(obsolete)
            #expect(model.panel == nil)
            model.beginSimilarity(entry)
            guard case .semanticSearch(let key) = model.panel else {
                Issue.record("当前目录应能从文档启动相似检索")
                return
            }
            #expect(key == entry.id)
            let session = SemanticPanelSession()
            session.start(model, intent: SemanticIntent(similarTo: entry.id), makeEncoder: Self.offline)
            try await settle(session)
            #expect(session.result?.hits.isEmpty == true)
            let size = CGSize(width: SemanticUI.minimumWidth, height: SemanticUI.minimumHeight)
            let sheet = SemanticSearchSheet(model: model, seed: entry.id, session: session)
            let host = NSHostingView(rootView: sheet.environment(\.colorScheme, .dark)
                .frame(width: size.width, height: size.height))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize == size)
        }
    }

    @Test func openVerifiedBodyWithoutChangingQuery() async throws {
        try await SOPFixture.run { model, entry in
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            let session = SemanticPanelSession()
            model.panel = .semanticSearch(nil)
            let original = model.query
            session.start(model, intent: try SemanticIntent(query: "确认"), makeEncoder: Self.offline)
            try await settle(session)
            let result = try #require(session.result)
            #expect(result.hits.map(\.id) == [entry.id])
            session.open(entry.id, in: model)
            try await settle(session)
            let target = try #require(model.clippingTarget)
            #expect(target.revision == ReadingRevision(entry))
            #expect(model.current == entry.id && model.panel == nil)
            #expect(model.query == original && !model.browsing)
            let reader = ReadingSession(entry: entry, history: model.readingHistory)
            reader.reveal(target)
            #expect(reader.visibleTarget == target.range)
            #expect((reader.page.text as NSString).substring(with: target.range) == "确认")
        }
    }

    @Test func changedDiskCannotOpenOldResult() async throws {
        try await SOPFixture.run { model, entry in
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            let session = SemanticPanelSession()
            model.panel = .semanticSearch(nil)
            session.start(model, intent: try SemanticIntent(query: "SOP"), makeEncoder: Self.offline)
            try await settle(session)
            let hit = try #require(session.result?.hits.first)
            let before = model.current
            var changed = entry.doc
            changed.body = "已由另一个窗口修改"
            let updated = try LibraryStore.save(changed, in: entry.library)
            session.open(hit.id, in: model)
            try await settle(session)
            #expect(session.issue == SemanticDestination.stale.message)
            #expect(model.panel != nil && model.current == before && model.clippingTarget == nil)
            #expect(try LibraryStore.load(at: updated.root).revision == updated.revision)
        }
    }

    @Test func refuseDuplicateOrOutOfBoundsBodyAnchors() async throws {
        try await SOPFixture.run { _, entry in
            let intent = try SemanticIntent(query: "复核")
            let full = SemanticPassage(origin: .body(utf16Offset: 0), text: entry.doc.body)
            #expect(throws: Problem.self) { try SemanticDestination.location(of: full, in: entry, intent: intent) }
            for offset in [-1, Int.max, 0] {
                let wrong = SemanticPassage(origin: .body(utf16Offset: offset), text: "确认")
                #expect(throws: Problem.self) { try SemanticDestination.location(of: wrong, in: entry, intent: intent) }
            }
            let title = SemanticPassage(origin: .title, text: entry.doc.title)
            let range = try SemanticDestination.location(of: title, in: entry, intent: intent)
            let page = ReadingPage(entry: entry, sourceID: nil)
            #expect((page.text as NSString).substring(with: range) == entry.doc.title)
        }
    }

    @Test func similarSeedAndSelectionAreBothVerified() async throws {
        try await SOPFixture.run { _, entry in
            let other = Document(title: "相关资料", body: "交付\n- 复核\n  - 确认\n- 完成")
            let library = try LibraryStore.save(other, in: entry.library)
            let selection = SemanticSelection(shelves: [.init(library: library, mode: .readOnly)],
                                                state: .init(), scope: .library(library.id))
            let intent = SemanticIntent(similarTo: entry.id)
            let corpus = try SemanticCorpus(selection: selection, intent: intent)
            let encoder = SemanticEncoder(detect: { _ in .simplifiedChinese }) { _ in
                .init(revision: 1, dimension: 2, vector: { _ in [1, 0] })
            }
            let result = try SemanticResults.evaluate(corpus, encoder: encoder)
            let hit = try #require(result.hits.first)
            #expect(hit.id.document == other.id)
            #expect(hit.id != entry.id)
            let target = try SemanticDestination.resolve(hit, selection: selection, intent: intent)
            #expect(target.revision.key == hit.id)
            let empty = SemanticSelection(shelves: [], state: .init(), scope: .all)
            #expect(throws: Problem.self) { try SemanticDestination.resolve(hit, selection: empty, intent: intent) }
            var seed = entry.doc
            seed.body = "已更新"
            _ = try LibraryStore.save(seed, in: library)
            #expect(throws: Problem.self) { try SemanticDestination.resolve(hit, selection: selection, intent: intent) }
        }
    }
}
