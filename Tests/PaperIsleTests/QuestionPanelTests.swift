import Foundation
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("范围问答面板")
struct QuestionPanelTests {
    private func settle(_ session: QuestionPanelSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func askWithinChecksAndDiscardOldResultsOnEditOrClose() async throws {
        try await CitationFixture.run { model, note, source in
            let session = QuestionPanelSession()
            let before = model.results.map(\.id)
            model.checked = [source.id]
            model.showLibraryQuestion()
            #expect(model.panel?.id == QuestionUI.panelID && !model.canAskLibrary)
            session.edit("当前")
            session.ask(model)
            try await settle(session)
            #expect(session.answer?.quotations.map(\.text) == ["当前文字"])
            #expect(session.answer?.coverage.inspected == 1)
            session.edit("第二")
            #expect(session.answer == nil && session.issue == nil)
            session.ask(model)
            session.edit("不存在")
            session.ask(model)
            try await settle(session)
            #expect(session.answer?.state == .insufficient)
            model.checked = [note.id]
            session.invalidateIfNeeded(QuestionPanelStamp(model))
            #expect(session.answer == nil && session.issue == QuestionPolicy.stale.message)
            session.ask(model)
            session.close()
            await Task.yield()
            #expect(session.answer == nil && !session.busy && session.text.isEmpty)
            #expect(model.results.map(\.id) == before && model.checked == [note.id])
        }
    }

    @Test func staleAndInvalidScopesNeverFallBackToAllDocuments() async throws {
        try await CitationFixture.run { model, _, source in
            let session = QuestionPanelSession()
            model.showLibraryQuestion()
            session.edit("当前")
            model.checked = [.init(library: source.library.id, document: UUID())]
            session.ask(model)
            try await settle(session)
            #expect(session.issue == QuestionPolicy.invalidScope.message && session.answer == nil)
            model.checked = [source.id]
            session.ask(model)
            model.search()
            try await settle(session)
            #expect(session.answer == nil && session.issue == QuestionPolicy.stale.message)
            model.panel = .advancedSearch
            session.ask(model)
            #expect(session.issue == QuestionUI.unavailable && !session.busy)
        }
    }

    @Test func rejectOverlongOrMultilinePastesWithoutSendingAPrefix() {
        let session = QuestionPanelSession()
        for bad in ["第一行\n第二行", String(repeating: "文", count: Policy.maxQuery + 1),
                    "A" + String(repeating: "\u{301}", count: ReadingPolicy.maxQueryBytes)] {
            session.edit(bad)
            #expect(session.text.isEmpty && session.issue == QuestionPolicy.invalid.message)
        }
        session.edit("新的问题")
        #expect(session.issue == nil && session.text == "新的问题")
    }

    @Test func narrowLightDarkAndEmptyLayouts() async throws {
        try await CitationFixture.run { model, _, source in
            model.checked = [source.id]
            model.showLibraryQuestion()
            for scheme in [ColorScheme.light, .dark] {
                for size in [CGSize(width: QuestionUI.minimumWidth, height: QuestionUI.minimumHeight),
                             CGSize(width: QuestionUI.width, height: QuestionUI.height)] {
                    for prompt in ["当前", "无关资料"] {
                        let session = QuestionPanelSession()
                        session.edit(prompt)
                        session.ask(model)
                        try await settle(session)
                        try #require(session.answer?.state == (prompt == "当前" ? .quotations : .insufficient))
                        let sheet = LibraryQuestionSheet(model: model, session: session)
                        let host = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme)
                            .frame(width: size.width, height: size.height))
                        host.layoutSubtreeIfNeeded()
                        #expect(host.fittingSize == size)
                    }
                }
            }
        }
    }
}
