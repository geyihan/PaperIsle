import Foundation
import Testing
@testable import PaperIsle

struct CalendarSyncPanelTests {
    private typealias Page = CalendarSyncPanelPage
    private enum Fixture {
        static let calendar = "target", calendars = [calendar: "编辑日历"]
        static let oldID = "previous", oldName = "校对日历"
        static let title = "核对稿件", project = "出版"
        static let interval = DateInterval(start: Date(timeIntervalSinceReferenceDate: 800_000_000), duration: 1_800)

        static func row(_ state: CalendarSyncRow.State, task: UUID = UUID(), remote: Bool = true) -> CalendarSyncRow {
            .init(id: UUID(), taskID: task, title: title, origin: .omniFocus, project: project,
                  calendarID: calendar, local: state == .unscheduled ? nil : interval,
                  remote: remote ? interval : nil, state: state)
        }
    }

    @Test("状态按排期实例统计，入口数量、只读日历和清单筛选一致")
    func statusMatchesPanel() {
        let task = UUID()
        let preview = [Fixture.row(.create, task: task), Fixture.row(.receive, task: task),
                       Fixture.row(.current), Fixture.row(.conflict), Fixture.row(.pending)]
        for calendars in [Fixture.calendars, [:]] {
            let report = CalendarSyncReport(rows: preview, calendars: calendars)
            let status = CalendarSyncStatus(report: report, busy: false, failed: false)
            let review = Page(preview, filter: status.filter, calendars: calendars)
            let changes = Page(preview, filter: .changes, calendars: calendars)
            #expect(status == .review(calendars.isEmpty ? 4 : 2))
            #expect(status.filter == .review)
            #expect(report.total == preview.count)
            #expect(report.review == review.rows.count)
            #expect(report.changes == changes.rows.count)
            #expect(CalendarSyncStatus(report: report, busy: false, failed: true) == status)
        }
    }

    @Test("未核对、无排期和核对失败不会显示已同步")
    func unverifiedStatus() {
        let empty = CalendarSyncReport(rows: [], calendars: [:])
        let current = CalendarSyncReport(rows: [Fixture.row(.current)], calendars: Fixture.calendars)
        #expect(CalendarSyncStatus(report: nil, busy: false, failed: false) == .unknown)
        #expect(CalendarSyncStatus(report: empty, busy: false, failed: false) == .empty)
        #expect(CalendarSyncStatus(report: current, busy: true, failed: false) == .working)
        #expect(CalendarSyncStatus(report: current, busy: false, failed: true) == .failed)
        #expect(CalendarSyncStatus(report: current, busy: false, failed: false) == .current)
    }

    @Test func scopeAndFilterRestrictEverySelectedOccurrence() {
        let task = UUID()
        let first = Fixture.row(.create, task: task), repeatTask = Fixture.row(.update, task: task)
        let blocked = Fixture.row(.conflict, task: task), otherTask = Fixture.row(.receive)
        let preview = [first, repeatTask, blocked, otherTask, Fixture.row(.current)]
        let scope = Page(preview, taskID: task, calendars: Fixture.calendars)
        #expect(scope.rows == [first, repeatTask, blocked])
        #expect(scope.selected(scope.batch) == [first, repeatTask])
        #expect(scope.selected([task]).isEmpty)
        #expect(scope.selected([first.id, blocked.id]).isEmpty)
        #expect(scope.selected([first.id, otherTask.id]).isEmpty)
        let changes = Page(preview, filter: .changes, calendars: Fixture.calendars)
        #expect(changes.rows == [first, repeatTask, otherTask])
        let review = Page(preview, filter: .review, calendars: Fixture.calendars)
        #expect(review.rows == [blocked])
        #expect(review.batch.isEmpty)
    }

    @Test func queryMatchesAccountProjectSourceAndTitleWithoutSelectingHiddenRows() {
        let row = Fixture.row(.create)
        for term in [Fixture.title, Fixture.project, row.origin.label.lowercased(), "编辑"] {
            #expect(Page([row], query: term, calendars: Fixture.calendars).batch == [row.id])
        }
        let hidden = Page([row], query: "其他", calendars: Fixture.calendars)
        #expect(hidden.selected([row.id]).isEmpty)
        for term in ["\n", String(repeating: Fixture.title, count: PlannerLayout.filterLimit)] {
            let invalid = Page([row], query: term, calendars: Fixture.calendars)
            #expect(!invalid.valid)
            #expect(invalid.selected([row.id]).isEmpty)
        }
    }

    @Test func boundedBatchNeverSilentlyTruncatesAnExplicitSelection() {
        let items = (0...CalendarSyncPolicy.batchLimit).map { _ in Fixture.row(.create) }
        let page = Page(items, calendars: Fixture.calendars)
        #expect(page.selected(page.batch) == Array(items.dropLast()))
        #expect(page.selected(Set(items.map(\.id))).isEmpty)
        #expect(page.selected([]).isEmpty)
    }

    @Test func destructiveAndConflictingActionsAreIndividual() {
        let names = Fixture.calendars
        var conflict = Fixture.row(.conflict)
        conflict.canUseCalendar = true
        #expect(conflict.reviewActions(in: names) == [.useCalendar, .useTask, .detach])
        conflict.canUseCalendar = false
        #expect(conflict.reviewActions(in: names) == [.useTask, .detach])
        #expect(Fixture.row(.current).reviewActions(in: names) == [.detach])
        #expect(Fixture.row(.unscheduled, remote: false).reviewActions(in: names).isEmpty)
        #expect(Fixture.row(.unscheduled).reviewActions(in: names) == [.remove])
        var detached = Fixture.row(.detached)
        detached.canRecreate = true
        #expect(detached.reviewActions(in: names) == [.recreate])
        detached.canRecreate = false
        #expect(detached.reviewActions(in: names).isEmpty)
        for state in [CalendarSyncRow.State.pending, .unavailable, .unmapped, .invalid] {
            #expect(Fixture.row(state).reviewActions(in: names).isEmpty)
            #expect(!Fixture.row(state).canBatch(in: names))
        }
    }

    @Test func removalUsesOriginalCalendarWhileAnUpdateShowsBothCalendars() {
        var names = Fixture.calendars
        var remove = Fixture.row(.unscheduled), move = Fixture.row(.update)
        remove.remoteCalendarID = Fixture.oldID
        move.remoteCalendarID = Fixture.oldID
        #expect(remove.reviewActions(in: names).isEmpty)
        names[Fixture.oldID] = Fixture.oldName
        #expect(remove.reviewActions(in: names) == [.remove])
        #expect(remove.destination(in: names) == Fixture.oldName)
        #expect(move.destination(in: names).hasPrefix(Fixture.oldName))
        #expect(Page([move], query: Fixture.oldName, calendars: names).batch == [move.id])
        names[Fixture.calendar] = nil
        #expect(Page([move], calendars: names).selected([move.id]).isEmpty)
    }

    @Test func confirmationRequiresTheSameVisiblePreviewAndPrivacySettings() {
        let revision = UUID(), names = Fixture.calendars
        var row = Fixture.row(.update)
        let page = Page([row], calendars: names)
        let ticket = CalendarSyncPanelConfirmation(rows: [row], action: nil, config: .init(),
            revision: revision, destination: row.destination(in: names))
        #expect(ticket.detail.contains(CalendarSyncPolicy.busyTitle))
        #expect(ticket.matches(page, selection: [row.id], revision: revision))
        #expect(!ticket.matches(page, selection: [], revision: revision))
        #expect(!ticket.matches(page, selection: [row.id], revision: UUID()))
        row.remoteCalendarID = Fixture.oldID
        let stale = Page([row], calendars: names)
        #expect(!ticket.matches(stale, selection: [row.id], revision: revision))

        var config = CalendarSyncConfig()
        config.includeTitles = true
        let conflict = Fixture.row(.conflict)
        let action = CalendarSyncPanelConfirmation(rows: [conflict], action: .useTask, config: config,
            revision: revision, destination: conflict.destination(in: names))
        #expect(action.detail.contains(CalendarWriteUI.disclose))
        #expect(!action.matches(page, selection: [], revision: revision))
        #expect(action.matches(Page([conflict], calendars: names), selection: [], revision: revision))
    }
}
