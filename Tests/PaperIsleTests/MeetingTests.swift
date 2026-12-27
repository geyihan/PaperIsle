import Foundation
import Testing
import SwiftUI
import IsleCore
import IsleStorage
@testable import PaperIsle

enum MeetingFixture {
    static let start = Date(timeIntervalSinceReferenceDate: 810_000_000)
    static let sources = ["local": "#3478BD"]
    static func row(_ slot: Date? = nil, change: TimeInterval = 0, name: String = "讨论",
                    calendar: String = "local") throws -> Meeting {
        try Meeting(calendar: calendar, item: "series", occurrence: slot, recurring: slot != nil,
                    start: start.addingTimeInterval(change), end: start.addingTimeInterval(change + 3600),
                    allDay: false, title: name, location: "会议室")
    }
}

@Suite("会议场次和访问范围")
struct MeetingSourceTests {
    typealias F = MeetingFixture
    @Test func seriesAndMovedExceptions() throws {
        let row = try F.row(F.start)
        #expect(try F.row(F.start, change: 60, name: "改期").id == row.id)
        #expect(try F.row(F.start.addingTimeInterval(60)).id != row.id)
        #expect(try F.row(F.start, calendar: "other").id != row.id)
        #expect(try F.row(change: 60).id == F.row().id)
        #expect(try F.row(name: "A\nB").title == "A B")
        #expect(throws: Problem.self) { try F.row(name: String(repeating: "a", count: MeetingPolicy.fieldLimit + 1)) }
        #expect(throws: Problem.self) { try F.row(calendar: "") }
    }

    @Test func revokedChangedOrAmbiguous() throws {
        let request = try MeetingRequest(on: F.start, selection: F.sources)
        try request.check(enabled: true, readable: true, selection: F.sources)
        let differentZone = try #require(TimeZone(secondsFromGMT: request.zone.secondsFromGMT() == 0 ? 3600 : 0))
        #expect(throws: Problem.self) {
            try request.check(enabled: true, readable: true, selection: F.sources, zone: differentZone)
        }
        #expect(throws: Problem.self) { try request.check(enabled: true, readable: false, selection: F.sources) }
        #expect(throws: Problem.self) { try request.check(enabled: true, readable: true, selection: [:]) }
        #expect(throws: Problem.self) { try request.check(enabled: false, readable: true, selection: F.sources) }
        #expect(throws: Problem.self) { try request.validated([F.row(), F.row()]) }
        #expect(throws: Problem.self) { try request.validated([F.row(change: 172800)]) }
        #expect(throws: Problem.self) { try MeetingRequest(on: .distantFuture, selection: F.sources) }
        #expect(throws: Problem.self) { try MeetingRequest(on: F.start, selection: [:]) }
    }
}

@Suite("会议清单与日视图")
struct MeetingPanelTests {
    @Test func overlappingRowsRemainSelectable() throws {
        let a = try MeetingFixture.row()
        let b = try MeetingFixture.row(calendar: "second")
        let clock = try #require(PlanClock(date: a.start))
        let selected = MeetingWindow(date: a.start, minute: clock.totalMinutes)
        #expect(selected.choices([a, b]).count == 2)
        #expect(selected.choices([try MeetingFixture.row(change: 900)]).isEmpty)
        #expect(!MeetingUI.time(a).isEmpty)
    }

    @MainActor @Test func offlineLayout() async throws {
        try await CitationFixture.run { model, _, _ in
            for scheme in [ColorScheme.light, .dark] {
                let panel = MeetingPanel(model: model, window: MeetingWindow(date: MeetingFixture.start, minute: nil))
                let size = CGSize(width: MeetingUI.minimumWidth, height: MeetingUI.minimumHeight)
                let host = NSHostingView(rootView: panel.environment(\.colorScheme, scheme)
                    .frame(width: size.width, height: size.height))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize == size)
            }
        }
    }
}

@MainActor @Suite("纪要与本机恢复")
struct MeetingNoteTests {
    @Test func creationAndReopen() async throws {
        try await CitationFixture.run { model, _, entry in
            let row = try MeetingFixture.row(name: "讨论\n- [ ] 不应自动执行")
            let book = try MeetingBook(home: model.files.home)
            let saved = try await book.save(row, library: entry.library.id, folder: nil, model: model, verify: {})
            let note = try #require(saved[row])
            let copy = try #require(model.materialEntry(note.key))
            #expect(copy.doc.body.contains(MeetingNotePolicy.actions))
            #expect(!copy.doc.body.contains("\n- [ ]"))
            #expect(note.draft == nil)
            #expect(try MeetingBook(home: model.files.home)[row] == note)
            await #expect(throws: Problem.self) {
                try await saved.save(row, library: entry.library.id, folder: nil, model: model, verify: {})
            }
            #expect(throws: Problem.self) { try book.check() }
        }
    }

    @Test func failureRetainsDestination() async throws {
        try await CitationFixture.run { model, _, entry in
            let row = try MeetingFixture.row()
            let book = try MeetingBook(home: model.files.home)
            let badFolder = UUID()
            await #expect(throws: Problem.self) {
                try await book.save(row, library: entry.library.id, folder: badFolder, model: model, verify: {})
            }
            let saved = try MeetingBook(home: model.files.home)
            let note = try #require(saved[row])
            #expect(note.draft?.folder == badFolder && model.materialEntry(note.key) == nil)
            #expect(note.destination(in: model.writable) == nil)
            #expect(throws: Problem.self) { try note.document(in: Shelf(library: entry.library, mode: .readOnly)) }
            #expect(throws: Problem.self) { try book.publish(note) }
            await #expect(throws: Problem.self) {
                try await saved.save(row, library: UUID(), folder: nil, model: model, verify: {})
            }
            #expect(try MeetingBook(home: model.files.home)[row] == note)
        }
    }

    @Test func interruptionAfterWritingUsesReservedDocument() async throws {
        try await CitationFixture.run { model, _, entry in
            let row = try MeetingFixture.row()
            let note = try MeetingNote(row, library: entry.library, folder: nil)
            #expect(note.destination(in: model.writable)?.library.root == entry.library.root)
            #expect(note.destination(in: [Shelf(library: entry.library, mode: .readOnly)]) == nil)
            let reserved = try MeetingBook(home: model.files.home).publish(note)
            let count = entry.library.documents.count
            try await model.createMeetingNote(note, book: reserved, verify: {})
            let reopened = try MeetingBook(home: model.files.home)
            let saved = try await reopened.save(row, library: nil, folder: nil, model: model, verify: {})
            #expect(saved[row]?.key == note.key && saved[row]?.draft == nil)
            #expect(model.materialEntry(note.key)?.library.documents.count == count + 1)
        }
    }

    @Test func refusedBeforeReservation() async throws {
        try await CitationFixture.run { model, _, entry in
            let row = try MeetingFixture.row()
            let book = try MeetingBook(home: model.files.home)
            await #expect(throws: Problem.self) {
                try await book.save(row, library: entry.library.id, folder: nil, model: model,
                                    verify: { throw MeetingPolicy.unavailable })
            }
            try book.check()
        }
    }
}

@Suite("指定纪要行动项")
struct MeetingActionTests {
    @Test func headingsAndFences() throws {
        let body = ["- [ ] 不在行动区", "## 行动项", "- [x] 完成", "- [ ] 核对发布",
                    "~~~", "- [ ] 示例", "~~~", "- [ ] 核对发布", "* [ ] 检查", "## 资料", "- [ ] 忽略"]
        let rows = try MeetingActions.parse(body.joined(separator: "\r\n"))
        #expect(rows.map(\.title) == ["检查"])
        #expect(rows.map(\.id) == [9])
        #expect(try MeetingActions.parse("## 讨论\n- [ ] 不收集").isEmpty)
    }

    @Test func extractionMatchesBindingForCheckedRowsAndAmbiguousTitles() throws {
        let heading = MeetingNotePolicy.actions
        let pending = "- [ ] 核对 Alpha"
        let same = [heading, "- [x] 核对 ALPHA", pending].joined(separator: "\n")
        let ambiguous = try MeetingActions.parse(same)
        #expect(ambiguous.isEmpty)
        let completed = (1..<MeetingActionPolicy.limit).map { "- [x] 第\($0)项" }
        let atLimit = ([heading] + completed + [pending]).joined(separator: "\n")
        let allowed = try MeetingActions.parse(atLimit)
        #expect(allowed.count == 1)
        #expect(allowed.first?.id == MeetingActionPolicy.limit + 1)
        #expect(throws: Problem.self) { try MeetingActions.parse(atLimit + "\n- [x] 另一项") }
        let invalid = "- [x] " + String(repeating: "字", count: MeetingActionPolicy.titleLimit + 1)
        #expect(throws: Problem.self) { try MeetingActions.parse([heading, invalid, pending].joined(separator: "\n")) }
    }

    @Test func refuseOversize() throws {
        let rows = (0...MeetingActionPolicy.limit).map { "- [ ] 第\($0)项" }.joined(separator: "\n")
        #expect(throws: Problem.self) { try MeetingActions.parse("## 行动项\n" + rows) }
        #expect(throws: Problem.self) {
            try MeetingActions.parse("## 行动项\n- [ ] " + String(repeating: "字", count: MeetingActionPolicy.titleLimit + 1))
        }
    }

    @MainActor @Test func unrelatedNotesNeverEnterPreview() async throws {
        try await CitationFixture.run { model, _, entry in
            let row = try MeetingFixture.row()
            let book = try await MeetingBook(home: model.files.home).save(row, library: entry.library.id,
                folder: nil, model: model, verify: {})
            let key = try #require(book[row]?.key)
            let page = try await MeetingActions.load(key, book: book, meeting: row, model: model, verify: {})
            #expect(page.rows.isEmpty)
            await #expect(throws: Problem.self) {
                try await MeetingActions.load(entry.id, book: book, meeting: row, model: model, verify: {})
            }
        }
    }
}

@MainActor @Suite("行动项确认与写入保护")
struct MeetingSubmissionTests {
    @Test func createsOnceAndRefusesUnverifiedSources() async throws {
        try await CitationFixture.run { model, _, entry in
            let row = try MeetingFixture.row()
            let book = try await MeetingBook(home: model.files.home).save(row, library: entry.library.id,
                folder: nil, model: model, verify: {})
            let key = try #require(book[row]?.key)
            let first = try #require(model.materialEntry(key))
            var note = first.doc
            note.body = "## 行动项\n- [ ] 核对\n- [ ] 复盘"
            _ = try LibraryStore.save(note, in: first.library)
            model.refresh()
            try await PDFPanelFixture.settle(PDFOriginalSession(), model)
            let preview = try await MeetingActions.load(key, book: book, meeting: row, model: model, verify: {})
            let action = try #require(preview.rows.first)
            let initial = model.plans.items
            let local = MeetingSubmission(preview: preview, action: action, destination: .local, version: model.plans.generation)
            let remote = MeetingSubmission(preview: preview, action: action, destination: .omniFocus, version: model.plans.generation)
            await #expect(throws: Problem.self) {
                try await remote.submit(meeting: row, book: book, model: model, checkGrant: {}, verify: {})
            }
            await #expect(throws: Problem.self) {
                try await local.submit(meeting: row, book: book, model: model, checkGrant: {}, verify: { throw MeetingPolicy.unavailable })
            }
            await #expect(throws: Problem.self) {
                try await local.submit(meeting: row, book: book, model: model,
                    checkGrant: { throw MeetingPolicy.unavailable }, verify: {})
            }
            #expect(model.plans.items == initial && model.taskLinks.items.isEmpty)
            try await local.submit(meeting: row, book: book, model: model, checkGrant: {}, verify: {})
            #expect(model.plans.items.count == initial.count + 1)
            #expect(model.plans.items.first?.key == key && model.plans.items.first?.title == action.title)
            #expect(throws: Problem.self) {
                try MeetingSubmission.checkDuplicate(action.title, key: key, plans: model.plans)
            }
            let other = try #require(preview.rows.last)
            let outdated = MeetingSubmission(preview: preview, action: other, destination: .local, version: model.plans.generation)
            let current = try #require(model.materialEntry(key))
            note.body = "## 行动项\n- [ ] 核对\n- [x] 复盘"
            // Another writer checked the action after confirmation, before this window refreshed.
            _ = try LibraryStore.save(note, in: current.library)
            await #expect(throws: Problem.self) {
                try await outdated.submit(meeting: row, book: book, model: model, checkGrant: {}, verify: {})
            }
            #expect(model.plans.items.count == initial.count + 1)
        }
    }

    @Test func uncertainReceiptBlocksBothDestinationsAfterRestart() async throws {
        try await CitationFixture.run { model, _, entry in
            try model.taskLinks.reserve(id: UUID(), key: entry.id, anchor: nil, title: "待核对")
            let reopened = PlanStore(home: model.files.home)
            #expect(throws: Problem.self) {
                try MeetingSubmission.checkDuplicate("待核对", key: entry.id, plans: reopened)
            }
        }
    }
}

@Suite("排期重叠与工作报告")
struct MeetingScheduleTests {
    @Test func boundariesAndUnavailableSources() throws {
        let start = MeetingFixture.start
        let range = try MeetingSchedule.interval(day: start, clock: .init(hour: 9, minute: 0), minutes: 60)
        let adjacent = CalendarBusySpan(start: range.end, end: range.end.addingTimeInterval(60), isAllDay: false)
        let same = CalendarBusySpan(start: range.start, end: range.end, isAllDay: false)
        let all = CalendarBusySpan(start: range.start, end: range.end, isAllDay: true)
        #expect(MeetingSchedule.notice(for: range, feed: .init(status: .ready, spans: [adjacent, all])) == nil)
        #expect(MeetingSchedule.notice(for: range, feed: .init(status: .ready, spans: [same])) == MeetingSchedule.warning)
        #expect(MeetingSchedule.notice(for: range, feed: .init(status: .partial)) == MeetingSchedule.unknown)
        #expect(throws: Problem.self) {
            try MeetingSchedule.interval(day: start, clock: .init(hour: 25, minute: 0), minutes: 60)
        }
    }

    @Test func occupiedTimeMatchesTimelineAndSyncedSeconds() throws {
        let day = try WeekPolicy.decode("2026-12-28")
        let clock = PlanClock(hour: 9, minute: 0)
        let start = try #require(clock.exactDate(on: day))
        let short = try MeetingSchedule.interval(day: day, clock: clock, minutes: 1)
        #expect(short.duration == Double(DayTimelineLayout.minBlockMinutes) * 60)
        let last = CalendarBusySpan(start: short.end.addingTimeInterval(-1), end: short.end, isAllDay: false)
        #expect(MeetingSchedule.notice(for: short, feed: .init(status: .ready, spans: [last])) == MeetingSchedule.warning)
        var task = PlanItem(title: "测试", origin: .omniFocus, planned: day, remoteID: "clock", remotePlan: day)
        let exact = start.addingTimeInterval(23)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: ["clock"], parents: [:],
                                  plannedDates: ["clock": exact], taskMeta: ["clock": .init(estimatedMinutes: 37)])
        let remote = try #require(try MeetingSchedule.interval(for: task, catalog: catalog, settings: .init()))
        #expect(remote.start == start && remote.end == exact.addingTimeInterval(37 * 60))
        let tail = CalendarBusySpan(start: remote.end.addingTimeInterval(-1), end: remote.end, isAllDay: false)
        let snapshot = DayTimelineLayout.build(date: day, items: [task], catalog: catalog, busy: [tail])
        #expect(snapshot.timedBlocks.first?.overlappingMeetings.count == 1)
        task.plannedClock = clock
        task.estimatedMinutes = 1
        #expect(try MeetingSchedule.interval(for: task, catalog: catalog, settings: .init()) == short)
        task.plannedClock = nil
        task.remotePlan = nil
        #expect(try MeetingSchedule.interval(for: task, catalog: catalog, settings: .init()) == nil)
    }

    @Test func civilDaysWithMissingMidnightDoNotLeakIntoNextPeriod() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Santiago"))
        let date = try #require(calendar.date(from: DateComponents(year: 2024, month: 9, day: 8, hour: 12)))
        let request = try MeetingRequest(on: date, calendar: calendar, selection: MeetingFixture.sources)
        #expect(calendar.component(.hour, from: request.day.start) == 1)
        #expect(try MeetingSummary.period(request, weekly: false) == request.day)
        let week = try MeetingSummary.period(request, weekly: true)
        #expect(calendar.component(.hour, from: week.end) == 0)
        #expect(calendar.component(.day, from: week.end) == 15)
        let next = CalendarBusySpan(start: request.day.end, end: request.day.end.addingTimeInterval(1800), isAllDay: false)
        #expect(throws: Problem.self) {
            try MeetingSummary(request: request, weekly: false, feed: .init(status: .ready, spans: [next]))
        }
    }

    @Test func weeklyAndDailyDoNotExposeMetadata() throws {
        let request = try MeetingRequest(on: MeetingFixture.start, selection: MeetingFixture.sources)
        let midnight = request.day.end
        let a = CalendarBusySpan(start: midnight.addingTimeInterval(-3600), end: midnight, isAllDay: false, title: "内部会议")
        let b = CalendarBusySpan(start: midnight.addingTimeInterval(-1800), end: midnight.addingTimeInterval(3600), isAllDay: false)
        let c = CalendarBusySpan(start: request.day.start, end: midnight, isAllDay: true)
        let week = try MeetingSummary(request: request, weekly: true, feed: .init(status: .ready, spans: [a,b,c]))
        let day = try MeetingSummary(request: request, weekly: false, feed: .init(status: .ready, spans: [a,a,c]))
        #expect(week.minutes == 120 && week.allDay == 1)
        #expect(day.minutes == 60 && day.allDay == 1)
        let original = PlanReport(title: "测试", body: "任务成果", markdown: "# 测试\n\n任务成果")
        let report = try week.appending(to: original)
        #expect(report.body.contains(MeetingSchedule.heading) && report.markdown.hasPrefix(original.markdown))
        #expect(!report.markdown.contains("内部会议"))
        #expect(throws: Problem.self) {
            try MeetingSummary(request: request, weekly: true, feed: .init(status: .denied))
        }
        #expect(throws: Problem.self) {
            try MeetingSummary(request: request, weekly: false, feed: .init(status: .ready, spans: [b]))
        }
    }
}

@Suite("会议集成与边界")
struct MeetingIntegrationTests {
    @Test func capacityAndBounds() throws {
        let request = try MeetingRequest(on: MeetingFixture.start, selection: MeetingFixture.sources)
        let begin = ContinuousClock.now
        let events = try (0..<MeetingPolicy.maxEvents).map { index in
            try MeetingFixture.row(MeetingFixture.start.addingTimeInterval(TimeInterval(index)))
        }
        let sorted = try request.validated(events)
        #expect(sorted.count == MeetingPolicy.maxEvents)
        #expect(throws: Problem.self) { try request.validated(events + [events[0]]) }
        let span = CalendarBusySpan(start: request.day.start, end: request.day.end, isAllDay: false)
        let many = Array(repeating: span, count: GanttSlotPlan.maxEvents)
        let result = try MeetingSummary(request: request, weekly: true, feed: .init(status: .ready, spans: many))
        #expect(result.minutes == Int(request.day.duration / GanttSlotPlan.secondsPerMinute))
        #expect(throws: Problem.self) {
            try MeetingSummary(request: request, weekly: true, feed: .init(status: .ready, spans: many + [span]))
        }
        print("Meeting bounds", sorted.count, many.count, begin.duration(to: .now))
    }

    @Test func damagedBookNeverReplaced() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appending(path: MeetingNotePolicy.file)
        let before = try MeetingBook(home: home)
        let bytes = Data("invalid".utf8)
        try bytes.write(to: url)
        #expect(throws: (any Error).self) { try MeetingBook(home: home) }
        #expect(throws: (any Error).self) { try before.check() }
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func invalidOccurrenceAndAllDay() throws {
        let start = MeetingFixture.start
        let end = start.addingTimeInterval(86400)
        #expect(throws: Problem.self) {
            try Meeting(calendar: "local", item: "series", occurrence: nil, recurring: true,
                        start: start, end: end, allDay: false, title: nil, location: nil)
        }
        #expect(throws: Problem.self) {
            try Meeting(calendar: "local", item: "series", occurrence: nil, recurring: false,
                        start: end, end: start, allDay: false, title: nil, location: nil)
        }
        let day = try Meeting(calendar: "local", item: "series", occurrence: start, recurring: true,
                              start: start, end: end, allDay: true, title: nil, location: nil)
        #expect(day.title == MeetingPolicy.untitled)
        #expect(MeetingWindow(date: start, minute: nil).choices([day]) == [day])
        #expect(MeetingWindow(date: start, minute: 0).choices([day]).isEmpty)
    }

    private actor Host: TaskDestination {
        let interrupt: Bool
        var requests = [TaskSubmission]()
        init(interrupt: Bool) { self.interrupt = interrupt }
        func create(_ request: TaskSubmission) async throws -> TaskReceipt {
            requests.append(request)
            if interrupt { throw CancellationError() }
            return TaskReceipt(id: "synthetic-task")
        }
        func statuses(_ ids: [String]) async throws -> [String: TaskLinkStatus] { [:] }
    }

    @MainActor @Test(arguments: [true, false]) func isolatedHost(interrupted: Bool) async throws {
        try await CitationFixture.run { model, _, entry in
            let host = Host(interrupt: interrupted)
            let transfer = TaskTransfer(store: model.taskLinks, destination: host, canAccess: { true })
            let action = MeetingActions.Action(id: 1, title: "核对上线")
            let draft = try MeetingSubmission.inboxDraft(action, entry: entry)
            if interrupted {
                await #expect(throws: Problem.self) { try await transfer.submit(draft) }
            } else { try await transfer.submit(draft) }
            let requests = await host.requests
            let sent = try #require(requests.first)
            #expect(requests.count == 1 && sent.project == nil && sent.title == action.title)
            #expect(!sent.note.contains(entry.doc.body) && sent.note.contains(draft.route.address))
            let reopened = PlanStore(home: model.files.home)
            #expect(reopened.taskLinks.items.first?.remoteID == (interrupted ? nil : "synthetic-task"))
            #expect(throws: Problem.self) {
                try MeetingSubmission.checkDuplicate(action.title, key: entry.id, plans: reopened)
            }
        }
    }
}
