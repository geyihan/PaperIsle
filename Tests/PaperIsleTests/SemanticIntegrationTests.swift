import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("本机语义检索集成验收")
struct SemanticIntegrationTests {
    private static let offline: @Sendable () -> SemanticEncoder = {
        SemanticEncoder(detect: { _ in nil }, load: { _ in nil })
    }

    @MainActor private func settle(_ model: Workspace, _ session: SemanticPanelSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while model.busySearching || session.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor @Test func forgottenVisitInvalidatesWithoutCatalogueReload() async throws {
        try await SOPFixture.run { model, entry in
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            model.update { $0.recordVisit(entry.id) }
            model.showRecent()
            let session = SemanticPanelSession()
            try await settle(model, session)
            model.panel = .semanticSearch(nil)
            session.start(model, intent: try SemanticIntent(query: "确认"), makeEncoder: Self.offline)
            try await settle(model, session)
            #expect(session.result?.hits.map(\.id) == [entry.id])
            let prior = model.selection.search.generation
            model.forgetVisit(entry.id)
            #expect(model.selection.search.generation == prior)
            #expect(SemanticScopeStamp(model) != session.stamp)
            session.open(entry.id, in: model)
            #expect(session.issue == SemanticPanelSession.changed)
            #expect(session.result == nil && model.clippingTarget == nil)
        }
    }

    @MainActor @Test func differentPanelAndCancelledOpenDoNotNavigate() async throws {
        try await SOPFixture.run { model, entry in
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            let session = SemanticPanelSession()
            let intent = try SemanticIntent(query: "确认")
            let old = model.current
            model.panel = .semanticSearch(nil)
            session.start(model, intent: intent, makeEncoder: Self.offline)
            try await settle(model, session)
            model.panel = .semanticSearch(entry.id)
            session.open(entry.id, in: model)
            #expect(session.issue == SemanticPanelSession.changed)
            model.panel = .semanticSearch(nil)
            session.start(model, intent: intent, makeEncoder: Self.offline)
            try await settle(model, session)
            try #require(session.result?.hits.first?.id == entry.id)
            session.open(entry.id, in: model)
            session.clear()
            await Task.yield()
            #expect(model.current == old && model.clippingTarget == nil && !session.busy)
        }
    }

    @Test func fullLibraryFiltersBeforeEncoding() throws {
        let docs = (0..<Policy.maxTopics).map { index in
            Document(title: "Article \(index)", body: index == 0 ? "Approved material" : "Excluded material",
                     tags: index == 0 ? ["选定"] : [])
        }
        let library = Library(id: UUID(), name: "测试", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: docs)
        let selection = SemanticSelection(shelves: [.init(library: library, mode: .readOnly)], state: .init(),
                                          scope: .all, filter: .init(tag: "选定"))
        let before = try SemanticCorpus(selection: selection, intent: .init(query: "approved"))
        var inputs = [String]()
        let encoder = SemanticEncoder(detect: { _ in .english }) { _ in
            .init(revision: 1, dimension: 2) { text in
                inputs.append(text)
                return [1, 0]
            }
        }
        let result = try SemanticResults.evaluate(before, encoder: encoder)
        #expect(inputs == ["approved", docs[0].title, docs[0].body])
        #expect(result.inspected == 1 && result.omitted == 0)
        #expect(result.hits.first?.method == .literal)
        #expect(result.hits.first?.id.document == docs[0].id)
    }

    @Test func hiddenMarkupCannotRedirectToTitle() throws {
        let doc = Document(title: "###", body: "### Heading\n内容")
        let library = Library(id: UUID(), name: "测试", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc])
        let entry = Entry(library: library, mode: .readOnly, doc: doc)
        let excerpt = SemanticPassage(origin: .body(utf16Offset: 0), text: doc.body)
        #expect(throws: Problem.self) {
            try SemanticDestination.location(of: excerpt, in: entry, intent: SemanticIntent(query: "###"))
        }
    }
}
