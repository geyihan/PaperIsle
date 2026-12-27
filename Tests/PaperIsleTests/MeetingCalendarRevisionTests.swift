import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("会议日历开关与读取版本")
struct MeetingCalendarRevisionTests {
    private func request(_ revision: UUID?) throws -> MeetingRequest {
        try MeetingRequest(on: MeetingFixture.start, selection: MeetingFixture.sources, revision: revision)
    }

    private func verify(_ request: MeetingRequest, revision: UUID?, enabled: Bool = true) throws {
        try request.check(enabled: enabled, readable: true, selection: MeetingFixture.sources,
                          zone: request.zone, revision: revision)
    }

    @Test func unchangedLegacyGrantEndsOnFirstEdit() throws {
        let legacy = try request(nil)
        try verify(legacy, revision: nil)
        #expect(throws: Problem.self) { try verify(legacy, revision: UUID()) }
        #expect(throws: Problem.self) { try verify(request(UUID()), revision: nil) }
    }

    @Test func selectionMustMatchTheCalendarSourceRules() throws {
        let color = try #require(MeetingFixture.sources.values.first)
        for invalid in [" ", "source\n", String(repeating: "x", count: MeetingPolicy.identifierLimit + 1)] {
            #expect(throws: Problem.self) {
                try MeetingRequest(on: MeetingFixture.start, selection: [invalid: color], revision: nil)
            }
        }
    }

    @Test func reenablingIdenticalSourcesRequiresANewRead() throws {
        let initial = UUID(), disabled = UUID(), enabledAgain = UUID()
        let old = try request(initial)
        let fresh = try request(enabledAgain)
        try verify(old, revision: initial)
        #expect(throws: Problem.self) { try verify(old, revision: disabled, enabled: false) }
        #expect(throws: Problem.self) { try verify(old, revision: enabledAgain) }
        try verify(fresh, revision: enabledAgain)
        #expect(old != fresh)
        #expect(old.sources == fresh.sources)
        #expect(old.day == fresh.day)
    }

    @Test func delayedReadAndReportKeepTheOriginalGrant() throws {
        let click = MeetingRequest.Ticket(revision: UUID())
        let retry = MeetingRequest.Ticket(revision: click.revision)
        #expect(click != retry)
        let delayed = try request(click.revision)
        let current = UUID()
        #expect(throws: Problem.self) { try verify(delayed, revision: current) }
        for weekly in [false, true] {
            let old = try MeetingSummary(request: delayed, weekly: weekly, feed: .init(status: .ready))
            let fresh = try MeetingSummary(request: request(current), weekly: weekly, feed: .init(status: .ready))
            #expect(old != fresh)
            #expect(throws: Problem.self) { try verify(old.request, revision: current) }
            try verify(fresh.request, revision: current)
        }
    }
}
