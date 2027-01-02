import Foundation
import Testing
@testable import PaperIsle

@Suite("ProjectPeriodPanel")
struct ProjectPeriodPanelTests {
    private let calendar = ProjectPeriodLogic.calendar(for: TimeZone(secondsFromGMT: 0) ?? .current)
    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d)) ?? .distantPast
    }

    @Test func defaultRangeCoversMonthEnd() {
        let normal = ProjectPeriodLogic.defaultRange(now: day(2027, 4, 12), calendar: calendar)
        #expect(normal.start == day(2027, 4, 12) && normal.end == day(2027, 4, 30))
        #expect(ProjectPeriodLogic.defaultRange(now: day(2028, 2, 3), calendar: calendar).end == day(2028, 2, 29))
        let last = ProjectPeriodLogic.defaultRange(now: day(2027, 12, 31), calendar: calendar)
        #expect(last.start == last.end)
    }

    @Test func dirtyDraftTracksDatesAndTrimmedNote() {
        let d = ProjectPeriodLogic.PeriodRange(start: day(2027, 1, 2), end: day(2027, 1, 31))
        let shifted = ProjectPeriodLogic.PeriodRange(start: day(2027, 1, 5), end: day(2027, 1, 31))
        #expect(!ProjectPeriodLogic.isDirty(current: d, baseline: nil, defaultRange: d, note: "  \n "))
        #expect(ProjectPeriodLogic.isDirty(current: d, baseline: nil, defaultRange: d, note: "进展"))
        #expect(ProjectPeriodLogic.isDirty(current: shifted, baseline: d, defaultRange: d, note: ""))
        #expect(!ProjectPeriodLogic.isDirty(current: d, baseline: d, defaultRange: d, note: ""))
    }

    @Test func saveConditionsAllowFirstSaveAndBlockFailures() {
        let d = ProjectPeriodLogic.PeriodRange(start: day(2027, 1, 2), end: day(2027, 1, 31))
        let rev = ProjectPeriodLogic.PeriodRange(start: day(2027, 2, 1), end: day(2027, 1, 31))
        func check(_ id: String = "p1", cur: ProjectPeriodLogic.PeriodRange? = nil,
                   base: ProjectPeriodLogic.PeriodRange? = nil, note: String = "", snap: Bool = true,
                   loading: Bool = false, saving: Bool = false, stale: Bool = false, zone: Bool = true) -> Bool {
            ProjectPeriodLogic.canSave(projectID: id, current: cur ?? d, baseline: base, defaultRange: d,
                                       note: note, hasSnapshot: snap, isLoading: loading, isSaving: saving,
                                       isStale: stale, isZoneCurrent: zone)
        }
        #expect(check())
        #expect(!check(base: d))
        #expect(check(base: d, note: "复盘"))
        #expect(!check("  "))
        #expect(!check(cur: rev))
        #expect(!check(snap: false))
        #expect(!check(loading: true))
        #expect(!check(saving: true))
        #expect(!check(stale: true))
        #expect(!check(zone: false))
    }

    @Test func openStaleAndFractionGuards() {
        let v1 = UUID(), v2 = UUID()
        let h1 = URL(fileURLWithPath: "/tmp/a"), h2 = URL(fileURLWithPath: "/tmp/b")
        #expect(ProjectPeriodLogic.canOpen(projectID: "p1", version: v1, generation: v1, issue: nil))
        #expect(!ProjectPeriodLogic.canOpen(projectID: "", version: v1, generation: v1, issue: nil))
        #expect(!ProjectPeriodLogic.canOpen(projectID: "p1", version: v1, generation: v2, issue: "err"))
        #expect(ProjectPeriodLogic.isStale(home: h1, currentHome: h2, version: v1, generation: v1, issue: nil))
        #expect(ProjectPeriodLogic.percent(.nan) == "0%")
        #expect(ProjectPeriodLogic.percent(1.4) == "100%")
    }

    @Test func reloadRefreshesCleanAndNoteOnlyDraftsWhilePreservingEditedDates() {
        let d = ProjectPeriodLogic.PeriodRange(start: day(2027, 1, 2), end: day(2027, 1, 31))
        let latest = ProjectPeriodLogic.PeriodRange(start: day(2027, 2, 1), end: day(2027, 2, 28))
        let nextDefault = ProjectPeriodLogic.PeriodRange(start: day(2027, 1, 3), end: day(2027, 1, 31))
        let dirtyDates = ProjectPeriodLogic.PeriodRange(start: day(2027, 1, 5), end: day(2027, 1, 31))

        #expect(!ProjectPeriodLogic.isDateDirty(current: d, baseline: d, defaultRange: d))
        #expect(ProjectPeriodLogic.isDirty(current: d, baseline: d, defaultRange: d, note: "仅有文字"))
        #expect(ProjectPeriodLogic.reloadedRange(
            current: d, baseline: d, defaultRange: d, latest: latest, newDefault: nextDefault,
            from: calendar, to: calendar
        ) == latest)
        #expect(ProjectPeriodLogic.reloadedRange(
            current: d, baseline: nil, defaultRange: d, latest: nil, newDefault: nextDefault,
            from: calendar, to: calendar
        ) == nextDefault)
        #expect(ProjectPeriodLogic.reloadedRange(
            current: dirtyDates, baseline: d, defaultRange: d, latest: latest, newDefault: nextDefault,
            from: calendar, to: calendar
        ) == dirtyDates)
        #expect(ProjectPeriodLogic.reloadedRange(
            current: dirtyDates, baseline: nil, defaultRange: d, latest: latest, newDefault: nextDefault,
            from: calendar, to: calendar
        ) == dirtyDates)
    }

    @Test func reloadAcrossTimeZonesPreservesDirtyYearMonthDay() throws {
        let east = ProjectPeriodLogic.calendar(for: try #require(TimeZone(secondsFromGMT: 8 * 3600)))
        let west = ProjectPeriodLogic.calendar(for: try #require(TimeZone(secondsFromGMT: -7 * 3600)))
        let eastDay: (Int, Int, Int) -> Date = { y, m, d in
            east.date(from: DateComponents(year: y, month: m, day: d)) ?? .distantPast
        }
        let baseline = ProjectPeriodLogic.PeriodRange(start: eastDay(2027, 4, 1), end: eastDay(2027, 4, 30))
        let dirtyDraft = ProjectPeriodLogic.PeriodRange(start: eastDay(2027, 4, 10), end: eastDay(2027, 4, 20))
        let latestInWest = ProjectPeriodLogic.PeriodRange(
            start: west.date(from: DateComponents(year: 2027, month: 5, day: 1)) ?? .distantPast,
            end: west.date(from: DateComponents(year: 2027, month: 5, day: 31)) ?? .distantPast
        )
        let defaultInWest = latestInWest

        let preserved = ProjectPeriodLogic.reloadedRange(
            current: dirtyDraft, baseline: baseline, defaultRange: baseline,
            latest: latestInWest, newDefault: defaultInWest, from: east, to: west
        )
        #expect(west.dateComponents([.year, .month, .day], from: preserved.start) == DateComponents(year: 2027, month: 4, day: 10))
        #expect(west.dateComponents([.year, .month, .day], from: preserved.end) == DateComponents(year: 2027, month: 4, day: 20))
        #expect(ProjectPeriodLogic.reloadedRange(
            current: baseline, baseline: baseline, defaultRange: baseline,
            latest: latestInWest, newDefault: defaultInWest, from: east, to: west
        ) == latestInWest)
    }

    @Test func saveValidationEnforcesMaxDaysWithCalendarAndMaxNote() throws {
        let d = ProjectPeriodLogic.PeriodRange(start: day(2027, 1, 2), end: day(2027, 1, 31))
        let maxEnd = try #require(calendar.date(byAdding: .day, value: ProjectPeriodLogic.maxDays - 1, to: d.start))
        let overEnd = try #require(calendar.date(byAdding: .day, value: ProjectPeriodLogic.maxDays, to: d.start))
        #expect(ProjectPeriodLogic.dayCount(from: d.start, to: maxEnd, calendar: calendar) == ProjectPeriodLogic.maxDays)
        #expect(ProjectPeriodLogic.canSave(
            projectID: "p1", current: .init(start: d.start, end: maxEnd), baseline: nil, defaultRange: d,
            note: "", hasSnapshot: true, isLoading: false, isSaving: false, isStale: false, isZoneCurrent: true, calendar: calendar
        ))
        #expect(!ProjectPeriodLogic.canSave(
            projectID: "p1", current: .init(start: d.start, end: overEnd), baseline: nil, defaultRange: d,
            note: "", hasSnapshot: true, isLoading: false, isSaving: false, isStale: false, isZoneCurrent: true, calendar: calendar
        ))

        let dstCal = ProjectPeriodLogic.calendar(for: try #require(TimeZone(identifier: "America/New_York")))
        let springStart = try #require(dstCal.date(from: DateComponents(year: 2027, month: 3, day: 14)))
        let springOverEnd = try #require(dstCal.date(byAdding: .day, value: ProjectPeriodLogic.maxDays, to: springStart))
        #expect(ProjectPeriodLogic.dayCount(from: springStart, to: springOverEnd, calendar: dstCal) == ProjectPeriodLogic.maxDays + 1)
        #expect(!ProjectPeriodLogic.canSave(
            projectID: "p1", current: .init(start: springStart, end: springOverEnd), baseline: nil, defaultRange: d,
            note: "", hasSnapshot: true, isLoading: false, isSaving: false, isStale: false, isZoneCurrent: true, calendar: dstCal
        ))

        let exactNote = String(repeating: "复", count: ProjectPeriodLogic.maxNote)
        let overNote = String(repeating: "复", count: ProjectPeriodLogic.maxNote + 1)
        #expect(ProjectPeriodLogic.canSave(
            projectID: "p1", current: d, baseline: d, defaultRange: d, note: exactNote,
            hasSnapshot: true, isLoading: false, isSaving: false, isStale: false, isZoneCurrent: true, calendar: calendar
        ))
        #expect(!ProjectPeriodLogic.canSave(
            projectID: "p1", current: d, baseline: d, defaultRange: d, note: overNote,
            hasSnapshot: true, isLoading: false, isSaving: false, isStale: false, isZoneCurrent: true, calendar: calendar
        ))
        #expect(ProjectPeriodLogic.isDirty(current: d, baseline: d, defaultRange: d, note: overNote))
    }
}
