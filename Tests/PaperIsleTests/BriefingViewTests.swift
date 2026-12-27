import Foundation
import AppKit
import Combine
import Testing
import IsleCore
@testable import PaperIsle

@Suite("简报范围与预览有效期")
struct BriefingViewTests {
    private typealias Input = BriefingViewInput
    private typealias State = BriefingViewState<String>

    private enum Sample {
        static let folder = "branch", other = "other", project = "project", tag = "tag"
        static let customer = OmniCustomerScope(folderID: folder, projectID: project, tagID: tag, sources: .all)
        static let now = MeetingFixture.start
        static let input = Input(customer: customer, since: now)
        static let old = "旧范围简报", current = "当前范围简报"
        static let malformed = "bad id", oversized = String(repeating: "a", count: TaskLinkPolicy.maxID + 1)
        static let invalidDate = Date(timeIntervalSinceReferenceDate: .nan)
    }

    @Test(arguments: CustomerSources.allCases)
    func changingFoldersDropsOnlyDependentFilters(sources: CustomerSources) {
        var input = Sample.input
        input.customer?.sources = sources
        let original = input
        input.selectFolder(Sample.folder)
        #expect(input == original)
        input.selectFolder(Sample.other)
        #expect(input.customer == OmniCustomerScope(folderID: Sample.other, sources: sources))
        input.selectFolder(nil)
        #expect(input.customer == nil)
    }

    @Test func requiresValidCustomerAndFiniteNonFutureStart() throws {
        let input = Sample.input
        #expect(!input.includeMaterials && !input.includeNotes && !input.includeMeeting)
        #expect(try input.validate(meeting: nil, request: nil, now: Sample.now) == Sample.customer)
        let invalid: [OmniCustomerScope?] = [
            nil, .init(folderID: ""), .init(folderID: Sample.folder, projectID: Sample.malformed),
            .init(folderID: Sample.folder, tagID: Sample.oversized)
        ]
        for customer in invalid {
            let changed = Input(customer: customer, since: Sample.now)
            #expect(throws: Problem.self) { try changed.validate(meeting: nil, request: nil, now: Sample.now) }
        }
        let future = try MeetingFixture.row().end
        for date in [future, .distantPast, Sample.invalidDate] {
            let changed = Input(customer: Sample.customer, since: date)
            #expect(throws: Problem.self) { try changed.validate(meeting: nil, request: nil, now: Sample.now) }
        }
        #expect(throws: Problem.self) { try input.validate(meeting: nil, request: nil, now: .distantFuture) }
    }

    @Test func meetingRequiresBothInputsAndActualDayOverlap() throws {
        let request = try MeetingRequest(on: Sample.now, selection: MeetingFixture.sources)
        let row = try MeetingFixture.row()
        let before = try MeetingFixture.row(change: request.day.start.timeIntervalSince(row.end))
        let after = try MeetingFixture.row(change: request.day.end.timeIntervalSince(row.start))
        let crossing = try MeetingFixture.row(change: request.day.start.timeIntervalSince(row.start)
            - row.end.timeIntervalSince(row.start) / 2)
        var input = Sample.input
        input.includeMeeting = true
        let invalid: [(Meeting?, MeetingRequest?)] = [
            (nil, nil), (row, nil), (nil, request), (before, request), (after, request)
        ]
        for (meeting, day) in invalid {
            #expect(throws: Problem.self) { try input.validate(meeting: meeting, request: day, now: Sample.now) }
        }
        for meeting in [row, crossing] {
            #expect(try input.validate(meeting: meeting, request: request, now: Sample.now) == Sample.customer)
        }
    }

    @Test func everyScopeChangeDiscardsDisplayedAndPendingContent() {
        let changes: [(inout Input) -> Void] = [
            { $0.selectFolder(Sample.other) }, { $0.selectFolder(nil) },
            { $0.customer?.projectID = nil }, { $0.customer?.tagID = nil }, { $0.customer?.sources = .omni },
            { $0.since = PlanPolicy.earliest }, { $0.includeMaterials.toggle() },
            { $0.includeNotes.toggle() }, { $0.includeMeeting.toggle() }
        ]
        for change in changes {
            var state = State(input: Sample.input)
            let first = state.start()
            state.input.selectFolder(Sample.folder)
            let accepted = state.accept(Sample.current, ticket: first)
            state.input = Sample.input
            #expect(accepted && state.result == Sample.current)
            change(&state.input)
            #expect(state.result == nil && state.ticket == nil)

            state.input = Sample.input
            let pending = state.start()
            change(&state.input)
            #expect(state.ticket == nil)
            state.input = Sample.input
            let late = state.accept(Sample.old, ticket: pending)
            #expect(!late && state.result == nil)
        }
    }

    @MainActor @Test func activationCannotSwallowAClockChangeForACustomerBriefing() {
        let center = NotificationCenter()
        var changes = [Notification.Name]()
        let subscription = BriefingUI.changes(forMeeting: false, center: center).sink { changes.append($0.name) }
        defer { subscription.cancel() }
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(changes.isEmpty)
        let clock: [Notification.Name] = [.NSCalendarDayChanged, .NSSystemTimeZoneDidChange]
        for event in clock {
            center.post(name: event, object: nil)
            center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        }
        #expect(changes == clock)
    }

    @Test func onlyLatestRequestCanFinishOnceAndInvalidationCancelsIt() {
        var state = State(input: Sample.input)
        let old = state.start()
        let latest = state.start()
        let late = state.accept(Sample.old, ticket: old)
        #expect(!late && state.ticket == latest && state.result == nil)
        let accepted = state.accept(Sample.current, ticket: latest)
        let duplicate = state.accept(Sample.old, ticket: latest)
        #expect(accepted && !duplicate && state.result == Sample.current)
        let next = state.start()
        #expect(state.result == nil && state.ticket == next)
        state.invalidate()
        let cancelled = state.accept(Sample.old, ticket: next)
        #expect(!cancelled && state.ticket == nil && state.result == nil)
    }
}
