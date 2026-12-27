import Foundation
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("本机检索窗口与请求生命周期")
struct SemanticPanelTests {
    private static let offline: @Sendable () -> SemanticEncoder = {
        SemanticEncoder(detect: { _ in nil }, load: { _ in
            Issue.record("测试不应加载实际语言资源")
            return nil
        })
    }

    private func settle(_ session: SemanticPanelSession, in model: Workspace) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while session.busy || model.busySearching {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func replacingAndCancellingDoNotChangeCatalogue() async throws {
        try await SOPFixture.run { model, entry in
            let session = SemanticPanelSession()
            let original = model.results.map(\.id)
            let initial = model.query
            let first = try SemanticIntent(query: "找不到的内容")
            let second = try SemanticIntent(query: "复核")
            session.start(model, intent: first, makeEncoder: Self.offline)
            session.start(model, intent: second, makeEncoder: Self.offline)
            try await settle(session, in: model)
            let result = try #require(session.result)
            #expect(result.hits.map(\.id) == [entry.id])
            #expect(result.hits.first?.method == .literal)
            #expect(result.usedFallback && SemanticUI.summary(result).contains(SemanticUI.fallback))
            #expect(session.issue == nil)
            session.start(model, intent: second, makeEncoder: Self.offline)
            session.clear()
            await Task.yield()
            #expect(!session.busy && session.result == nil && session.stamp == nil)
            #expect(model.query == initial)
            #expect(model.results.map(\.id) == original)
        }
    }

    @Test func staleScopeCannotRetainExcerpts() async throws {
        try await SOPFixture.run { model, _ in
            let session = SemanticPanelSession()
            let text = try SemanticIntent(query: "复核")
            session.start(model, intent: text, makeEncoder: Self.offline)
            try await settle(session, in: model)
            let stamp = try #require(session.stamp)
            model.search()
            try await settle(session, in: model)
            let current = SemanticScopeStamp(model)
            #expect(stamp != current)
            session.invalidateIfNeeded(current)
            #expect(session.result == nil && session.issue == SemanticPanelSession.changed)
            model.inProgress = true
            session.start(model, intent: text, makeEncoder: Self.offline)
            #expect(!session.busy && session.issue == SemanticPanelSession.unavailable)
            model.inProgress = false
            session.start(model, intent: text, makeEncoder: Self.offline)
            model.setScope(.saved)
            try await settle(session, in: model)
            #expect(session.result == nil)
            session.start(model, intent: text, makeEncoder: Self.offline)
            try await settle(session, in: model)
            #expect(session.result?.hits.isEmpty == true)
        }
    }

    @Test func localPanelFitsWithoutChangingQuery() async throws {
        try await SOPFixture.run { model, _ in
            let old = model.query
            for appearance in [ColorScheme.light, .dark] {
                for size in [CGSize(width: SemanticUI.minimumWidth, height: SemanticUI.minimumHeight),
                             CGSize(width: SemanticUI.width, height: SemanticUI.height)] {
                    let session = SemanticPanelSession()
                    session.start(model, intent: try SemanticIntent(query: "交付"), makeEncoder: Self.offline)
                    try await settle(session, in: model)
                    let sheet = SemanticSearchSheet(model: model, session: session)
                    let host = NSHostingView(rootView: sheet.environment(\.colorScheme, appearance)
                        .frame(width: size.width, height: size.height))
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize == size)
                }
            }
            #expect(model.query == old && model.panel == nil)
        }
    }
}
