import Foundation
import Testing
@testable import PaperIsle

@Suite("Apple 日历双向同步决策与时间防重")
struct CalendarSyncDecisionTests {
    private typealias Decision = CalendarSyncDecision
    private typealias Candidate = CalendarTaskProjection.Candidate
    private enum F {
        static let day = "2026-12-28"
        static let clock = PlanClock(hour: 9, minute: 0)
        static let minutes = 45
        static let duration = TimeInterval(minutes) * GanttSlotPlan.secondsPerMinute
        static let next = PlanClock(hour: 10, minute: 0)
        static let partMinutes = 30
        static let title = "示例任务", renamed = "示例日程"
        static let calendar = "calendar", event = "event", other = "other", action = "action"
        static let partialMinute = TimeInterval(1)
    }

    // Fail the test if inspecting a preview ever writes, or tries to recover a
    // pending event by searching for the task's new time instead of the receipt.
    private struct DecisionReader: CalendarEventTransport {
        enum Failure: Error { case unexpectedRead, unexpectedWrite }
        let expected: CalendarSyncLink?
        let response: CalendarEventRecord?

        func lookup(_ record: CalendarEventRecord) throws -> CalendarEventRecord? {
            guard expected?.status == .linked, expected?.record == record else { throw Failure.unexpectedRead }
            return response
        }
        func recover(token: UUID, calendarID: String, interval: DateInterval,
                     titleHash: String) throws -> CalendarEventRecord? {
            guard let expected, expected.status == .pending, expected.token == token,
                  expected.calendarID == calendarID, expected.interval == interval,
                  expected.titleHash == titleHash else { throw Failure.unexpectedRead }
            return response
        }
        func save(_ draft: CalendarEventDraft, replacing expected: CalendarEventRecord?,
                  authorize: () throws -> Void) throws -> CalendarEventRecord { throw Failure.unexpectedWrite }
        func remove(_ expected: CalendarEventRecord, authorize: () throws -> Void) throws { throw Failure.unexpectedWrite }
        func createCalendar(name: String, accountID: String,
                            authorize: () throws -> Void) throws -> String { throw Failure.unexpectedWrite }
    }

    private let item: PlanItem
    private let slot: DateInterval
    private let draft: CalendarEventDraft
    private let pending: CalendarSyncLink
    private let linked: CalendarSyncLink
    private let baseline: CalendarEventRecord

    init() throws {
        let day = try WeekPolicy.decode(F.day)
        let start = try #require(F.clock.exactDate(on: day))
        let item = PlanItem(title: F.title, planned: day, plannedClock: F.clock, estimatedMinutes: F.minutes)
        let slot = DateInterval(start: start, duration: F.duration)
        let draft = CalendarEventDraft(token: UUID(), calendarID: F.calendar, interval: slot,
                                       title: CalendarSyncPolicy.busyTitle)
        let record = CalendarEventRecord(token: draft.token, eventID: F.event, calendarID: F.calendar,
                                         interval: slot, titleHash: draft.titleHash)
        self.item = item
        self.slot = slot
        self.draft = draft
        baseline = record
        var link = CalendarSyncLink(item: item, draft: draft)
        pending = link
        try link.adopt(record)
        linked = link
    }

    private var earlier: DateInterval { .init(start: slot.start.addingTimeInterval(-F.duration), duration: F.duration) }
    private var later: DateInterval { .init(start: slot.end, duration: F.duration) }

    private func event(at interval: DateInterval, id: String = F.event, calendar: String = F.calendar,
                       token: UUID? = nil, title: String = CalendarSyncPolicy.busyTitle) -> CalendarEventRecord {
        let value = CalendarEventDraft(token: token ?? draft.token, calendarID: calendar, interval: interval, title: title)
        return .init(token: value.token, eventID: id, calendarID: calendar, interval: interval, titleHash: value.titleHash)
    }

    private func inspect(_ local: DateInterval?, link: CalendarSyncLink?, remote: CalendarEventRecord?,
                         task: PlanItem? = nil, target: String? = F.calendar, titles: Bool = false) throws -> Decision {
        let candidate = Candidate(item: task ?? item, calendarID: target, interval: local)
        var archive = CalendarSyncArchive()
        archive.config.enabled = true
        archive.config.defaultCalendarID = F.calendar
        archive.config.origins = [.local, .omniFocus]
        archive.config.includeTitles = titles
        if let link { archive.links[link.occurrence] = link }
        try archive.validate()
        let reader = DecisionReader(expected: link, response: remote)
        let result = try Decision.inspect(candidate, archive: archive, events: reader)
        return try #require(result)
    }

    @Test("新任务只在允许时写标题，重复预览不因随机标识失效")
    func previewPrivacy() throws {
        let first = try inspect(slot, link: nil, remote: nil)
        let second = try inspect(slot, link: nil, remote: nil)
        #expect(first.row.state == .create && first.draft?.title == CalendarSyncPolicy.busyTitle)
        #expect(first.draft?.token != second.draft?.token)
        #expect(first.samePreview(as: second))
        let visible = try inspect(slot, link: nil, remote: nil, titles: true)
        #expect(visible.draft?.title == item.title)
        #expect(!first.samePreview(as: visible))
        var completed = item
        completed.status = .done
        let done = try inspect(nil, link: linked, remote: baseline, task: completed)
        #expect(done.row.state == .update && done.draft?.interval == slot)
        #expect(done.draft?.title == CalendarSyncPolicy.completionPrefix + CalendarSyncPolicy.busyTitle)
        #expect(done.draft?.token == linked.token)
    }

    @Test("仅本地改期更新原日程，仅日历改期回读，双方收敛后重复执行无新写入")
    func oneSideChanged() throws {
        let original = try inspect(slot, link: linked, remote: baseline)
        #expect(original.row.state == .current && original.allows(.detach))
        let outbound = try inspect(earlier, link: linked, remote: baseline)
        #expect(outbound.row.state == .update && outbound.draft?.token == linked.token)
        let moved = event(at: later)
        let inbound = try inspect(slot, link: linked, remote: moved)
        #expect(inbound.row.state == .receive && inbound.row.remote == later && inbound.row.local == slot)
        let same = try inspect(later, link: linked, remote: moved)
        #expect(same.row.state == .current)
        var refreshed = linked
        try refreshed.adopt(moved)
        let repeated = try inspect(later, link: refreshed, remote: moved)
        #expect(repeated.row.state == .current && repeated.draft?.matches(moved) == true)
        let partial = DateInterval(start: slot.start.addingTimeInterval(F.partialMinute), duration: slot.duration)
        #expect(try inspect(slot, link: linked, remote: event(at: partial)).row.state == .invalid)
    }

    @Test("拆段更新原镜像，日历移动首段若重叠、越过后续段或超出总估时，停止自动回流")
    func firstPartConflicts() throws {
        let day = try #require(item.planned)
        let other = PlanSchedulePart(day: day, clock: F.next, minutes: F.partMinutes)
        var divided = item
        var first = PlanSchedulePart(day: day, clock: F.clock, minutes: F.minutes - F.partMinutes)
        try divided.setScheduleParts([first, other])
        let shortened = try first.interval()
        let update = try inspect(shortened, link: linked, remote: baseline, task: divided)
        #expect(update.row.state == .update && update.row.firstPartOnly && update.draft?.token == linked.token)
        #expect(update.draft?.interval == shortened && update.row.id == item.reviewIdentity)
        let mirrors = CalendarMirrorIndex(links: [linked.occurrence: linked])
        #expect(mirrors.contains(url: CalendarEventMarker.url(linked.token), eventID: F.event, calendarID: F.calendar,
                                 start: slot.start, end: slot.end))
        first.minutes = F.minutes
        divided.estimatedMinutes = F.minutes + F.partMinutes
        try divided.setScheduleParts([first, other])
        let allowed = try inspect(slot, link: linked, remote: event(at: earlier), task: divided)
        #expect(allowed.row.state == .receive && allowed.row.firstPartOnly && !allowed.row.invalidFirstPart)
        let adjacent = try other.interval()
        let after = DateInterval(start: adjacent.end, duration: slot.duration)
        let tooLong = DateInterval(start: slot.start, duration: slot.duration + GanttSlotPlan.secondsPerMinute)
        let calendars = [F.calendar: F.calendar]
        for target in [later, after, tooLong] {
            let blocked = try inspect(slot, link: linked, remote: event(at: target), task: divided)
            #expect(blocked.row.state == .conflict && !blocked.row.canBatch(in: calendars))
            #expect(blocked.row.invalidFirstPart)
            #expect(!blocked.allows(.useCalendar) && blocked.row.reviewActions(in: calendars) == [.useTask, .detach])
        }
    }

    @Test("完成分段任务后日历也有改动，保留双方冲突提示，不误报首段无效")
    func completedPartConflict() throws {
        var completed = item
        let day = try #require(completed.planned)
        try completed.setScheduleParts([.init(day: day, clock: F.clock, minutes: F.minutes)])
        completed.status = .done
        completed.completed = slot.end
        let conflict = try inspect(slot, link: linked, remote: event(at: earlier), task: completed)
        #expect(conflict.row.state == .conflict && conflict.row.firstPartOnly)
        #expect(!conflict.row.invalidFirstPart && !conflict.allows(.useCalendar))
        #expect(conflict.row.reviewActions(in: [F.calendar: F.calendar]) == [.useTask, .detach])
    }

    @Test("同时改期必须人工选择，跨日历和完成任务不能用日历覆盖")
    func conflict() throws {
        let moved = event(at: later)
        let both = try inspect(earlier, link: linked, remote: moved)
        #expect(both.row.state == .conflict)
        #expect(both.allows(.useCalendar) && both.allows(.useTask) && both.allows(.detach))
        #expect(!both.allows(.recreate) && !both.allows(.remove))
        let redirected = try inspect(slot, link: linked, remote: moved, target: F.other)
        #expect(redirected.row.state == .conflict && !redirected.allows(.useCalendar))
        var completed = item
        completed.status = .done
        let finished = try inspect(slot, link: linked, remote: moved, task: completed)
        #expect(finished.row.state == .conflict && !finished.allows(.useCalendar))
    }

    @Test("日历改标题需确认，接受后不循环覆盖，之后仍能回读改期")
    func acceptedTitle() throws {
        let renamed = event(at: slot, title: F.renamed)
        #expect(try inspect(slot, link: linked, remote: renamed).row.state == .conflict)
        var accepted = linked
        try accepted.adopt(renamed)
        accepted.acceptedLocalTitle = draft.titleHash
        #expect(try inspect(slot, link: accepted, remote: renamed).row.state == .current)
        let moved = event(at: later, title: F.renamed)
        #expect(try inspect(slot, link: accepted, remote: moved).row.state == .receive)
        #expect(try inspect(slot, link: accepted, remote: renamed, titles: true).row.state == .update)
    }

    @Test("外部删除或主动断开只提供手动重建，未排期和未映射不能自动删除")
    func detachedAndRemoval() throws {
        var detached = linked
        detached.status = .detached
        for link in [linked, detached] {
            let missing = try inspect(slot, link: link, remote: nil)
            #expect(missing.row.state == .detached && missing.allows(.recreate))
            #expect(!missing.allows(.remove) && !missing.allows(.useTask))
            let unscheduled = try inspect(nil, link: link, remote: nil)
            #expect(!unscheduled.allows(.recreate))
        }
        let unscheduled = try inspect(nil, link: linked, remote: baseline)
        #expect(unscheduled.row.state == .unscheduled && unscheduled.allows(.remove))
        let unmapped = try inspect(slot, link: linked, remote: baseline, target: nil)
        #expect(unmapped.row.state == .unmapped && !unmapped.allows(.remove))
    }

    @Test("保存中断仅接纳原标记、原日历、原时间和原标题匹配的回执")
    func pendingRecovery() throws {
        let recovered = try inspect(later, link: pending, remote: baseline)
        #expect(recovered.row.state == .current && recovered.event == baseline)
        var confirmed = pending
        let receipt = try #require(recovered.event)
        try confirmed.adopt(receipt)
        let next = try inspect(later, link: confirmed, remote: receipt)
        #expect(next.row.state == .update && next.draft?.token == pending.token)
        let misses: [CalendarEventRecord?] = [nil, event(at: later), event(at: slot, token: UUID()),
            event(at: slot, calendar: F.other), event(at: slot, title: F.renamed)]
        for miss in misses {
            let blocked = try inspect(slot, link: pending, remote: miss)
            #expect(blocked.row.state == .pending && blocked.event == nil)
            #expect(!blocked.allows(.recreate) && !blocked.allows(.useTask) && !blocked.allows(.remove))
        }
    }

    @Test("未选来源、已失联、未排期及已完成的新任务不创建日程")
    func skipIneligibleTasks() throws {
        let reader = DecisionReader(expected: nil, response: nil)
        var archive = CalendarSyncArchive()
        archive.config.enabled = true
        archive.config.defaultCalendarID = F.calendar
        var excluded = item
        excluded.origin = .omniFocus
        excluded.remoteID = F.action
        let unselected = Candidate(item: excluded, calendarID: F.calendar, interval: slot)
        #expect(try Decision.inspect(unselected, archive: archive, events: reader) == nil)
        archive.config.origins.insert(.omniFocus)
        var missing = excluded
        missing.missing = true
        var unscheduled = item
        unscheduled.plannedClock = nil
        unscheduled.planned = nil
        var done = item
        done.status = .done
        done.completed = slot.end
        for candidate in [Candidate(item: missing, calendarID: F.calendar, interval: slot),
                          Candidate(item: unscheduled, calendarID: F.calendar, interval: nil),
                          Candidate(item: done, calendarID: F.calendar, interval: slot)] {
            let skipped = try Decision.inspect(candidate, archive: archive, events: reader)
            #expect(skipped == nil)
        }
    }

    @Test("已关联日程任一身份变化均不自动认领")
    func rejectForeignIdentity() throws {
        for foreign in [event(at: slot, id: F.other), event(at: slot, calendar: F.other), event(at: slot, token: UUID())] {
            let decision = try inspect(slot, link: linked, remote: foreign)
            #expect(decision.row.state == .unavailable && !decision.allows(.useTask))
        }
    }

    @Test("OmniFocus 重复任务新实例不复用旧日程")
    func newOccurrence() throws {
        var task = item
        task.origin = .omniFocus
        task.remoteID = F.action
        task.reviewID = UUID()
        var prior = CalendarSyncLink(item: task, draft: draft)
        try prior.adopt(baseline)
        task.reviewID = UUID()
        let next = try inspect(slot, link: prior, remote: baseline, task: task)
        #expect(next.row.state == .create && next.row.id == task.reviewIdentity)
        #expect(next.draft?.token != prior.token && next.link == nil)
    }

    @Test("时间防重只排除同一关联日程，保留同时间的无关会议与已解除日程")
    func mirrorIdentity() {
        let original = CalendarMirrorIndex.scheduled([item], catalog: nil)
        #expect(original == [item.reviewIdentity])
        var cleared = item
        cleared.plannedClock = nil
        #expect(CalendarMirrorIndex.scheduled([cleared], catalog: nil).isEmpty)
        #expect(CalendarMirrorIndex.scheduled([], catalog: nil).isEmpty)
        var cancelled = item
        cancelled.status = .cancelled
        #expect(CalendarMirrorIndex.scheduled([cancelled], catalog: nil).isEmpty)
        let marker = CalendarEventMarker.url(linked.token)
        let index = CalendarMirrorIndex(links: [linked.occurrence: linked])
        func matches(_ url: URL?, id: String? = F.event, calendar: String = F.calendar,
                     at interval: DateInterval) -> Bool {
            index.contains(url: url, eventID: id, calendarID: calendar, start: interval.start, end: interval.end)
        }
        #expect(!index.contains(url: marker, eventID: F.event, calendarID: F.calendar, start: slot.start,
                                end: slot.end, standalone: false))
        #expect(matches(marker, at: slot) && matches(marker, at: later))
        #expect(!matches(nil, at: slot))
        #expect(!matches(CalendarEventMarker.url(UUID()), at: slot))
        #expect(!matches(marker.appending(path: F.other), at: slot))
        #expect(!matches(marker, id: nil, at: slot))
        #expect(!matches(marker, id: F.other, at: slot))
        #expect(!matches(marker, calendar: F.other, at: slot))
        var detached = linked
        detached.status = .detached
        let inactive = CalendarMirrorIndex(links: [detached.occurrence: detached])
        #expect(!inactive.contains(url: marker, eventID: F.event, calendarID: F.calendar,
                                   start: slot.start, end: slot.end))
    }

    @Test("回执待核对时只排除原时段的带标记日程")
    func pendingMirror() {
        let index = CalendarMirrorIndex(links: [pending.occurrence: pending])
        let marker = CalendarEventMarker.url(pending.token)
        func matches(_ url: URL?, calendar: String = F.calendar, at interval: DateInterval) -> Bool {
            index.contains(url: url, eventID: nil, calendarID: calendar, start: interval.start, end: interval.end)
        }
        #expect(matches(marker, at: slot))
        #expect(!matches(marker, at: later))
        #expect(!matches(nil, at: slot))
        #expect(!matches(marker, calendar: F.other, at: slot))
    }
}
