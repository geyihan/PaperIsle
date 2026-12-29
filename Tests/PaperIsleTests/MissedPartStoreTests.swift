import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("已过时段核对、存储与补排")
struct MissedPartStoreTests {
    private struct Header: Decodable { let schema: Int }
    private enum F {
        static let day = "2026-12-28"
        static let title = "复习实验", other = "核对实验记录", note = "第一章", edit = "变更"
        static let morning = PlanCapacitySettings().workdayStart
        static let evening = PlanCapacitySettings().workdayEnd
        static let estimate = 120, block = 60, spent = 20, gap = block - spent
        static let calendar = "example-calendar", event = "example-event"
        static let single = 1
    }

    private let day: Date, next: Date, now: Date

    init() throws {
        let monday = try WeekPolicy.decode(F.day)
        day = monday
        next = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: monday)?.end)
        now = try #require(F.evening.exactDate(on: monday))
    }

    private func isolated(_ body: (PlanStore, URL, MissedPartReview) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        var item = PlanItem(title: F.title, estimatedMinutes: F.estimate)
        let part = PlanSchedulePart(day: day, clock: F.morning, minutes: F.block)
        try item.setScheduleParts([part, .init(day: next, clock: F.morning, minutes: F.block, schedulePinned: true)])
        try store.save(item, replacing: nil)
        let current = try #require(store.items.first)
        let review = try MissedPartReview(item: current, partID: part.id, day: day,
                                          version: store.generation, now: now)
        try body(store, home, review)
    }

    private func actual(_ review: MissedPartReview) -> PlanWorkSpan {
        let first = review.interval.start
        return .init(start: first, end: first.addingTimeInterval(TimeInterval(F.spent * PlanWorkPolicy.secondsPerMinute)))
    }

    @Test("部分完成后按缺口顺延，撤销顺延保留核对，撤回用时保留原时段历史")
    func approveAndUndo() throws {
        try isolated { store, home, review in
            let file = home.appending(path: PlanArchivePolicy.file)
            let bytes = try Data(contentsOf: file)
            let saved = try store.resolveMissedPart(review, choice: .partial(actual(review)), omniEnabled: false, now: now)
            #expect(saved.actualMinutes == F.spent && saved.estimatedMinutes == F.estimate)
            #expect(saved.scheduleParts?.first == review.item.scheduleParts?.last)
            #expect(saved.scheduleParts?.count == F.single && saved.hasSchedulePin)
            #expect(saved.latestProgress?.reviewedPart == review.part)
            #expect(try Data(contentsOf: home.appending(path: PlanGoalUpgradeBackup.file)) == bytes)
            let header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: file))
            #expect(header.schema == PlanArchivePolicy.goalSchema)
            #expect(PlanStore(home: home).items == [saved])
            #expect(throws: Problem.self) {
                try store.resolveMissedPart(review, choice: .partial(actual(review)), omniEnabled: false, now: now)
            }
            let batch = SmartBatchInput(source: .evening, day: next, version: store.generation,
                                        omniEnabled: false, items: [saved], now: now)
            let request = try SmartBatchPanelDraft(input: batch).request(for: batch)
            #expect(request.remaining[saved.id] == F.estimate - F.spent)
            let preferences = store.preferences
            func preview() throws -> SmartBatchPlan {
                try SmartBatchPlan(request: request, now: now, feed: .init(status: .off), enabled: false,
                                   readable: false, items: [saved], catalog: nil, preferences: preferences,
                                   dependencies: [], archive: .init(home: home))
            }
            let proposal = try preview(), revision = UUID()
            #expect(proposal.rows.first?.minutes == F.gap)
            let count = try store.commitSmartBatch(proposal, refreshed: preview(), calendarRevision: revision, now: now)
            #expect(count == F.single)
            let booked = try #require(store.items.first)
            #expect(booked.scheduledPartMinutes == F.estimate - F.spent)
            #expect(booked.scheduleParts?.first == saved.scheduleParts?.first)
            #expect(try PlanRemainder(item: booked, now: now).gapMinutes == .zero)
            try store.undoSmartBatch(try #require(store.smartBatchUndo), calendarRevision: revision)
            #expect(store.items == [saved])
            let session = try #require(saved.latestProgress?.sessionID)
            let undone = try store.removeWork(session, for: saved, version: store.generation)
            #expect(undone.actualSeconds == .zero && undone.latestProgress?.sessionID == nil)
            #expect(undone.latestProgress?.reviewedPart == review.part)
            let week = try ReportPeriod(unit: .week, focus: day, now: now)
            let record = try #require(WeekReflectionProgress(item: undone, period: week)?.entries.first)
            #expect(undone.latestProgress?.reviewLabel == PlanProgressPolicy.reservationReview)
            #expect(record.reviewLabel == PlanProgressPolicy.reservationReview)
            #expect(PlanStore(home: home).items == [undone])
        }
    }

    @Test("未执行不会替换上次推进或计为实际用时，原周可查且不可改写")
    func skippedReviewHistory() throws {
        try isolated { store, home, review in
            let first = try store.recordProgress(.init(item: review.item, version: store.generation),
                                                 summary: F.note, next: "", omniEnabled: false, now: day)
            let later = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
            let old = try MissedPartReview(item: first, partID: review.part.id, day: day,
                                           version: store.generation, now: later)
            let saved = try store.resolveMissedPart(old, choice: .skipped, omniEnabled: false, now: later)
            let archived = try #require(saved.progressLog?.entries.last)
            #expect(archived.reviewedPart == review.part && archived.isMissedReservationNote)
            #expect(saved.latestProgress == first.latestProgress && saved.actualSeconds == .zero)
            let week = try ReportPeriod(unit: .week, focus: day, now: later)
            let history = try #require(WeekReflectionProgress(item: saved, period: week))
            let record = try #require(history.entries.first)
            #expect(record.id == archived.id && record.next.contains(WeekPolicy.key(day)))
            #expect(archived.reviewLabel == PlanProgressPolicy.reservationReview)
            #expect(record.reviewLabel == PlanProgressPolicy.reservationReview)
            let progress = try #require(history.entries.last)
            #expect(progress.summary == F.note && progress.reviewLabel == nil)
            #expect(throws: Problem.self) {
                try store.recordProgress(.init(item: saved, version: store.generation), summary: F.edit,
                                         next: "", editing: archived.id, omniEnabled: false, now: later)
            }
            var restored = saved
            try restored.setScheduleParts([review.part])
            #expect(throws: Problem.self) { try restored.validate() }
            #expect(PlanStore(home: home).items == [saved])
        }
    }

    @Test("待关联或已关联的首段禁止切换，解除后不主动改日历")
    func calendarReceipt() throws {
        try isolated { store, home, review in
            let calendar = CalendarSyncStore(home: home)
            var snapshot = try calendar.read()
            var archive = snapshot.value
            let draft = CalendarEventDraft(token: UUID(), calendarID: F.calendar,
                                           interval: review.interval, title: review.item.title)
            var link = CalendarSyncLink(item: review.item, draft: draft)
            for state in [CalendarSyncLink.Status.pending, .linked] {
                if state == .linked {
                    try link.adopt(.init(token: draft.token, eventID: F.event, calendarID: draft.calendarID,
                                         interval: draft.interval, titleHash: draft.titleHash))
                }
                archive.links[review.item.reviewIdentity] = link
                snapshot = try calendar.save(archive, replacing: snapshot)
                #expect(throws: Problem.self) {
                    try store.resolveMissedPart(review, choice: .partial(actual(review)), omniEnabled: false, now: now)
                }
                #expect(store.generation == review.version && store.items == [review.item])
            }
            link.status = .detached
            archive.links[review.item.reviewIdentity] = link
            snapshot = try calendar.save(archive, replacing: snapshot)
            let saved = try store.resolveMissedPart(review, choice: .skipped, omniEnabled: false, now: now)
            #expect(saved.latestProgress == nil && saved.scheduleParts?.count == F.single)
            #expect(try calendar.read() == snapshot)
        }
    }

    @Test("暂不处理不写入，其他任务用时冲突时事务整体拒绝")
    func atomicOverlap() throws {
        try isolated { store, home, review in
            let unchanged = try store.resolveMissedPart(review, choice: .later, omniEnabled: false, now: now)
            #expect(unchanged == review.item && store.generation == review.version)
            var other = PlanItem(title: F.other)
            try other.recordWork(.init(kind: .manual, spans: [actual(review)]))
            try store.save(other, replacing: nil)
            let prior = store.items, version = store.generation
            let request = try MissedPartReview(item: review.item, partID: review.part.id, day: day,
                                               version: version, now: now)
            #expect(throws: Problem.self) {
                try store.resolveMissedPart(request, choice: .partial(actual(review)), omniEnabled: false, now: now)
            }
            #expect(store.generation == version && store.items == prior)
            #expect(PlanStore(home: home).items == prior)
        }
    }

    @Test("升级副本无法保存时保留计划、用时和内存版本")
    func failedBackup() throws {
        try isolated { store, home, review in
            let archive = home.appending(path: PlanArchivePolicy.file)
            let bytes = try Data(contentsOf: archive)
            let backup = home.appending(path: PlanGoalUpgradeBackup.file)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            #expect(throws: Problem.self) {
                try store.resolveMissedPart(review, choice: .partial(actual(review)), omniEnabled: false, now: now)
            }
            #expect(store.generation == review.version && store.items == [review.item])
            #expect(try Data(contentsOf: archive) == bytes)
        }
    }

    @Test("校验原段与补录起止，拒绝伪造的越界时段及工作范围外提交")
    func validateArchiveAndScope() throws {
        try isolated { store, home, review in
            let span = actual(review)
            var forged = try review.applying(.partial(span), now: now)
            let sessionID = try #require(forged.latestProgress?.sessionID)
            let minute = TimeInterval(PlanWorkPolicy.secondsPerMinute)
            let early = PlanWorkSpan(start: span.start.addingTimeInterval(-minute), end: span.end)
            forged.workLog = PlanWorkLog(sessions: [.init(id: sessionID, kind: .manual, spans: [early])])
            forged.actualMinutes = early.seconds / PlanWorkPolicy.secondsPerMinute
            try forged.validateWorkLog()
            #expect(throws: Problem.self) { try forged.validate() }

            var linked = review.item
            let project = try PlanFacet.local(F.other)
            linked.project = project
            try store.save(linked, replacing: review.item)
            var preferences = store.preferences
            preferences.workScope.excludedProjects = [project.id]
            try store.configure(preferences)
            let request = try MissedPartReview(item: linked, partID: review.part.id, day: day,
                                               version: store.generation, now: now)
            #expect(throws: Problem.self) {
                try store.resolveMissedPart(request, choice: .skipped, omniEnabled: false, now: now)
            }
            #expect(PlanStore(home: home).items == [linked])
        }
    }
}
