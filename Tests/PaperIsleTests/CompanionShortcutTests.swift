import Foundation
import Testing
@testable import PaperIsle

struct CompanionShortcutTests {
    @Test func systemNavigationRejectsCommandsAndExtraInput() throws {
        for page in [CompanionAction.today, .status] {
            let target = try page.route(identifier: nil)
            let url = try #require(URL(string: target.address))
            #expect(ReadingDestination(url) == .companion(target))
            #expect(throws: (any Error).self) { try page.route(identifier: "task") }
            for suffix in ["/", "/a", "?sync=1", "#start"] {
                let bad = try #require(URL(string: target.address + suffix))
                #expect(ReadingDestination(bad) == nil)
            }
            let version = UUID()
            let request = OmniCompanionRequest(route: target, version: version)
            #expect(throws: (any Error).self) {
                try request.selection(enabled: false, version: version, items: [], catalog: nil, preferences: .init())
            }
        }
        for action in [CompanionAction.task, .project, .perspective, .focus] {
            for id in ["","bad.1","a,b","a?start=1","a%23","a/b",String(repeating:"a",count:TaskLinkPolicy.maxID+1)] {
                #expect(throws: (any Error).self) { try action.route(identifier: id) }
            }
            let target = try action.route(identifier: "Q1_a")
            #expect(target.address.hasSuffix("/Q1_a"))
        }
    }

    @Test func unverifiedBuildDoesNotAdvertiseNativeActions() {
        #if !PAPERISLE_VERIFIED_APP_INTENTS
        #expect(!PaperIsleNavigationIntent.isDiscoverable)
        #endif
    }
}
