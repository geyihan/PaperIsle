import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 失联副本清理审查")
struct OmniMissingCleanupTests {
    private typealias Review = OmniMissingCleanup.Review
    private typealias Protection = OmniMissingCleanup.Protection

    private enum Sample {
        static let title = "核对目录", note = "保留本机内容", whitespace = "  \n "
        static let monday = "2026-12-14", stamp = Date(timeIntervalSinceReferenceDate: 800_000_000)
        static let source = "cycle", history = "cycle.0", other = "cycleNext"
        static let invalid = "invalid/identifier", invalidNote = "非法\u{0}内容"
        static let project = PlanFacet(id: "shop", path: ["书店", "开业筹备"])
        static let keyword = " 筹备 ", unmatched = "已调拨"
        static let line = 1, overflow = 1
        static let partialMinute = PlanWorkPolicy.secondsPerMinute - 1
    }

    private typealias S = Sample

    private func task(_ id: String = UUID().uuidString, missing: Bool = true, day: Date? = nil) -> PlanItem {
        PlanItem(title: S.title, origin: .omniFocus, planned: day, original: day,
                 remoteID: id, missing: missing, remotePlan: day)
    }

    private func link(_ remote: String?, key: EntryKey = EntryKey(library: UUID(), document: UUID())) -> TaskLink {
        TaskLink(id: UUID(), key: key, anchor: nil, title: S.title, created: S.stamp,
                 remoteID: remote, status: remote == nil ? nil : .missing, checked: remote == nil ? nil : S.stamp)
    }

    private func review(_ items: [PlanItem], weeks: [WeekSnapshot] = [], links: [TaskLink] = []) throws -> Review {
        try Review(items: items, weeks: weeks, links: links, version: UUID())
    }

    @Test("仅有累计工时也保护，重复实例不明确时不允许挪用")
    func protectTime() throws {
        var item = task()
        try OmniSafety.checkAmbiguousTime(item)
        item.actualMinutes = 25
        let result = try review([item])
        #expect(result.rows.first?.protection == .time)
        #expect(throws: Problem.self) { try result.preview(selection: [item.id]) }
        #expect(throws: Problem.self) { try OmniSafety.checkAmbiguousTime(item) }
    }

    @Test("不足一分钟的专注和无日期旧计时均阻止清理与重复实例误归属")
    func protectPartialMinute() throws {
        let seconds = S.partialMinute
        let span = PlanWorkSpan(start: S.stamp, end: S.stamp.addingTimeInterval(TimeInterval(seconds)))
        for session in [PlanWorkSession(kind: .focus, spans: [span]),
                        PlanWorkSession(kind: .focus, spans: [], undatedSeconds: seconds)] {
            var item = task()
            try item.recordWork(session)
            #expect(item.actualMinutes == nil && item.actualSeconds == seconds)
            let result = try review([item])
            #expect(result.rows.first?.protection == .time)
            #expect(throws: Problem.self) { try result.preview(selection: [item.id]) }
            #expect(throws: Problem.self) { try OmniSafety.checkAmbiguousTime(item) }
            try item.removeWork(session.id)
            try OmniSafety.checkAmbiguousTime(item)
            #expect(try review([item]).rows.first?.protection == nil)
        }
    }

    @Test("只列失联副本，同名任务按本机标识选择，预览保留底层顺序及版本")
    func exactSelection() throws {
        let local = PlanItem(title: S.title)
        let markdown = PlanItem(title: S.title, origin: .markdown, key: EntryKey(library: UUID(), document: UUID()),
                                markdown: PlanMarkdown(line: S.line, text: S.title, heading: nil))
        let live = task(missing: false)
        let mirror = task(day: try WeekPolicy.decode(S.monday))
        var finished = task(), cancelled = task()
        finished.status = .done
        finished.completed = S.stamp
        cancelled.status = .cancelled
        let version = UUID(), items = [local, mirror, live, finished, markdown, cancelled]
        let result = try Review(items: items, weeks: [], links: [], version: version)
        #expect(result.rows.map(\.item) == [mirror, finished, cancelled])
        #expect(result.duplicateTitles == [S.title])
        #expect(try review([mirror, live, local]).duplicateTitles.isEmpty)
        #expect(result.rows.allSatisfy { $0.protection == nil })
        let preview = try result.preview(selection: [cancelled.id, mirror.id])
        #expect(preview.version == version && preview.items == [mirror, cancelled])
        #expect(try result.preview(selection: [mirror.id]).id != preview.id)
        for id in [live.id, local.id, markdown.id, UUID()] {
            #expect(throws: Problem.self) { try result.preview(selection: [mirror.id, id]) }
        }
        #expect(throws: Problem.self) { try result.preview(selection: []) }
        #expect(try review([]).rows.isEmpty)
    }

    @Test("全选范围限于搜索结果中可清理项，超长或非法搜索不返回选择集")
    func filteredEligibility() throws {
        typealias Page = OmniMissingCleanup.Page
        var included = task(), protected = task()
        let outside = task()
        included.project = S.project
        protected.project = S.project
        protected.note = S.note
        let result = try review([included, outside, protected])
        let filtered = try Page(result, query: S.keyword)
        #expect(filtered.rows.map(\.id) == [included.id, protected.id])
        #expect(try result.preview(selection: filtered.eligible).items == [included])
        #expect(try Page(result, query: S.title).eligible == [included.id, outside.id])
        #expect(try Page(result, query: S.unmatched).rows.isEmpty)
        #expect(throws: Problem.self) { try Page(result, query: S.invalidNote) }
        let excess = String(repeating: S.title, count: PlannerLayout.filterLimit + S.overflow)
        #expect(throws: Problem.self) { try Page(result, query: excess) }
    }

    @Test("保护本地信息、独立排期、所有改期历史和异常状态，混选不返回部分预览")
    func protectsLocalWork() throws {
        let day = try WeekPolicy.decode(S.monday)
        let next = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        var note = task(), whitespace = task(), extra = task(), local = task(day: day)
        note.note = S.note
        whitespace.note = S.whitespace
        extra.extra = true
        local.remotePlan = nil
        var moved = task(day: day), fetched = task(day: next), cleared = task(day: day)
        moved.moves = [.init(from: day, to: next, reason: S.note, at: day),
                       .init(from: next, to: day, reason: S.note, at: next)]
        fetched.original = day
        fetched.moves = [.init(from: day, to: next, reason: PlanArchivePolicy.remoteMove, at: next)]
        cleared.planned = nil
        cleared.moves = [.init(from: day, to: nil, reason: S.note, at: next)]
        var doing = task(), inconsistent = task()
        doing.status = .doing
        inconsistent.original = day
        let safe = task(), protected = [note, whitespace, extra, local, moved, fetched, cleared, doing, inconsistent]
        let result = try review(protected + [safe])
        let reasons: [Protection?] = [.note, .note, .extra, .schedule, .moves, .moves, .moves, .abnormal, .abnormal, nil]
        #expect(result.rows.map(\.protection) == reasons)
        for item in protected {
            #expect(throws: Problem.self) { try result.preview(selection: [safe.id, item.id]) }
        }
        #expect(try result.preview(selection: [safe.id]).items == [safe])
    }

    @Test("任务内关联与独立关联档都能阻止清理，待核对的同名链接不猜测归属")
    func protectsBothLinkSources() throws {
        var cached = task()
        cached.key = EntryKey(library: UUID(), document: UUID())
        let linked = task(), unrelated = task(), source = task(S.source)
        let links = [link(linked.remoteID), link(nil), link(S.history)]
        let result = try review([cached, linked, source, unrelated], links: links)
        let reasons: [Protection?] = [.linked, .linked, .series, nil]
        #expect(result.rows.map(\.protection) == reasons)
        #expect(try result.preview(selection: [unrelated.id]).items == [unrelated])
    }

    @Test("快照同时保护最初任务与滚动后的复盘实例，旧档无复盘标识时也保护重复来源")
    func protectsWeekAndOccurrences() throws {
        let day = try WeekPolicy.decode(S.monday)
        var source = task(S.source, missing: false, day: day), other = task(S.other, missing: false, day: day)
        let saved = try WeekSnapshot.capture(items: [source, other], start: day, at: day)
        source.missing = true
        other.missing = true
        var history = task(S.history)
        let distinct = task()
        let legacy = try review([source, history, distinct])
        let expected: [Protection?] = [.series, .series, nil]
        #expect(legacy.rows.map(\.protection) == expected)
        #expect(try review([source, task(S.history, missing: false)]).rows.first?.protection == .series)
        #expect(try review([history]).rows.first?.protection == .series)

        history.reviewID = source.id
        source.reviewID = UUID()
        let current = try review([source, history, other, distinct], weeks: [saved])
        let references: [Protection?] = [.week, .week, .week, nil]
        #expect(current.rows.map(\.protection) == references)
        #expect(throws: Problem.self) { try current.preview(selection: [other.id, distinct.id]) }
        #expect(try review([source, history, distinct]).rows.map(\.protection) == expected)
    }

    @Test("拒绝混乱的身份、无效状态、重复周次、损坏的任务关联与超限输入")
    func malformedSourcesFailClosed() throws {
        let safe = task(), remote = try #require(safe.remoteID)
        var invalid = task(), local = PlanItem(title: S.title)
        invalid.reviewID = UUID()
        local.missing = true
        for items in [[safe, safe], [safe, task(remote, missing: false)], [task(S.invalid)], [invalid], [local]] {
            #expect(throws: Problem.self) { try review(items) }
        }
        let day = try WeekPolicy.decode(S.monday)
        var week = try WeekSnapshot.capture(items: [], start: day, at: day)
        #expect(throws: Problem.self) { try review([safe], weeks: [week, week]) }
        let weeks = Array(repeating: week, count: WeekPolicy.maxWeeks + S.overflow)
        #expect(throws: Problem.self) { try review([safe], weeks: weeks) }
        week.notes.summary = S.invalidNote
        #expect(throws: Problem.self) { try review([safe], weeks: [week]) }

        let linked = link(remote), pending = link(nil)
        var damaged = linked
        damaged.checked = nil
        let crowded = (.zero...TaskLinkPolicy.maxPerDocument).map { link(String($0), key: pending.key) }
        let excess = Array(repeating: linked, count: TaskLinkArchivePolicy.maxItems + S.overflow)
        for links in [[linked, linked], [linked, link(remote)], [pending, link(nil, key: pending.key)],
                      [damaged], [link(S.invalid)], crowded, excess] {
            #expect(throws: Problem.self) { try review([safe], links: links) }
        }
        let items = Array(repeating: safe, count: PlanPolicy.maxItems + S.overflow)
        #expect(throws: Problem.self) { try review(items) }
    }

    @Test("满容量失联档不截断，超限选择和取消操作不会产生预览")
    func limitsAndCancellation() async throws {
        let items = (.zero..<PlanPolicy.maxItems).map { task(String($0)) }
        let result = try review(items)
        var selection = Set(items.map(\.id))
        let preview = try result.preview(selection: selection)
        #expect(preview.items.count == items.count)
        #expect(preview.items.first == items.first && preview.items.last == items.last)
        selection.insert(UUID())
        #expect(throws: Problem.self) { try result.preview(selection: selection) }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try result.preview(selection: [])
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
