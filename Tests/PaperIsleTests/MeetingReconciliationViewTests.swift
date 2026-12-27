import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("会议行动项状态与单行确认", .serialized)
struct MeetingReconciliationViewTests {
    private typealias UI = MeetingReconciliationUI
    private typealias Checkbox = UI.Checkbox
    private typealias Page = MeetingReconciliation
    private typealias Locator = MeetingActionLocator

    private enum Sample {
        static let title = String(repeating: "稿", count: MeetingActionPolicy.titleLimit)
        static let completed = "已完成", reopened = "已重开", dropped = "已放弃"
        static let synced = MeetingFixture.start
        static let invalidDates: [Date?] = [
            nil, Date.distantPast, Date.distantFuture, Date(timeIntervalSinceReferenceDate: .nan)
        ]
        static let blocked: [Page.Status] = [
            .claimable, .moved, .pending, .missing, .replaced, .restricted, .unsynced, .orphaned
        ]

        static func line(checked: Bool) -> String {
            let marker = checked ? ChecklistSyntax.complete : ChecklistSyntax.pending
            return "  * [\(marker)] " + title
        }

        static func source(checked: Bool) throws -> Locator.Row {
            let body = [MeetingNotePolicy.actions, line(checked: checked)].joined(separator: "\r\n")
            return try #require(try Locator.parse(body).first)
        }

        static func row(_ source: Locator.Row, remote: Bool = true, status: Page.Status = .bound,
                        location: Locator.Resolution? = nil, line: Int? = nil) -> Page.Row {
            Page.Row(id: UUID(), line: line ?? source.id, location: location ?? .exact(source),
                     remote: remote, status: status, taskTitle: source.title,
                     project: nil, instance: UUID(), choices: [])
        }
    }

    @Test func syncTimeBelongsOnlyToRemoteTasks() throws {
        let source = try Sample.source(checked: false)
        func display(remote: Bool, synced: Date?) -> Checkbox {
            Checkbox(row: Sample.row(source, remote: remote), label: Sample.completed,
                     desiredChecked: true, synced: synced, writable: true)
        }
        let local = display(remote: false, synced: Sample.synced)
        #expect(local.syncText == nil && local.desiredChecked == true)
        let remote = display(remote: true, synced: Sample.synced)
        let stamp = Sample.synced.formatted(OmniSyncUI.date.year())
        #expect(remote.syncText == UI.lastSync + stamp)
        #expect(remote.label == Sample.completed && remote.desiredChecked == true)
        for invalid in Sample.invalidDates {
            let unavailable = display(remote: true, synced: invalid)
            #expect(unavailable.syncText == UI.noSync && unavailable.desiredChecked == nil)
        }
    }

    @Test func uncertainBindingsOrLocationsNeverOfferConfirmation() throws {
        let source = try Sample.source(checked: false)
        let locations: [Locator.Resolution] = [.candidate(source), .ambiguous, .missing]
        let rows = Sample.blocked.map { Sample.row(source, status: $0) }
            + locations.map { Sample.row(source, location: $0) }
            + [Sample.row(source, line: PlanPolicy.maxMarkdownLine)]
        for row in rows {
            let display = Checkbox(row: row, label: Sample.completed, desiredChecked: true,
                                   synced: Sample.synced, writable: true)
            #expect(display.desiredChecked == nil)
        }
        let dropped = Checkbox(row: Sample.row(source), label: Sample.dropped, desiredChecked: nil,
                               synced: Sample.synced, writable: true)
        #expect(dropped.label == Sample.dropped && dropped.desiredChecked == nil)
        let unknown = Checkbox(row: Sample.row(source), label: nil, desiredChecked: true,
                               synced: Sample.synced, writable: true)
        #expect(unknown.label == UI.unknownState && unknown.desiredChecked == nil)
    }

    @Test(arguments: [true, false])
    func onlyWritableDifferencesOfferOneLinePreview(desired: Bool) throws {
        let source = try Sample.source(checked: !desired)
        let label = desired ? Sample.completed : Sample.reopened
        func display(_ line: Locator.Row, writable: Bool) -> Checkbox {
            Checkbox(row: Sample.row(line), label: label, desiredChecked: desired,
                     synced: Sample.synced, writable: writable)
        }
        let same = try Sample.source(checked: desired)
        #expect(display(same, writable: true).desiredChecked == nil)
        let locked = display(source, writable: false)
        #expect(locked.readOnly && locked.desiredChecked == nil)
        let checkbox = display(source, writable: true)
        #expect(checkbox.desiredChecked == desired && checkbox.label == label)

        _ = NSApplication.shared
        let size = CGSize(width: MeetingUI.minimumWidth, height: MeetingUI.minimumHeight)
        let view = MeetingCheckboxConfirmation(line: source.id, before: Sample.line(checked: source.checked),
            after: Sample.line(checked: desired), checkbox: checkbox,
            cancel: { Issue.record("预览时触发了取消") }, confirm: { Issue.record("预览时触发了写回") })
        for scheme in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme)
                .frame(width: size.width, height: size.height))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize == size)
        }
    }
}
