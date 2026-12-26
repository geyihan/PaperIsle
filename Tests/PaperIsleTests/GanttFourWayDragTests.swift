import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图四向拖拽、同步顺移与 OmniFocus 扩展写回")
struct GanttFourWayDragTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    private func isolated(_ run: @MainActor (PlanStore) throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await MainActor.run { try run(PlanStore(home: root)) }
    }

    @Test("条体水平拖拽按单天宽度计算正负偏移与目标日期")
    func horizontalBodyDragShiftsTargetDay() throws {
        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        let box = CGRect(x: 120, y: 40, width: 700, height: GanttUI.row)
        let item = PlanItem(title: "拖动任务", planned: monday, durationDays: 5)
        let span = try #require(GanttScheduleSpan.resolve(for: item, planned: monday, catalog: nil))

        let map = try #require(GanttFourWayHitMap(period: period, size: box.size, span: span, canMove: true, canMoveDue: false))
        let bar = try #require(map.barRect)
        let firstBand = try #require(period.dayBands.first)
        let dayWidth = (firstBand.end - firstBand.start) * box.width
        let press = CGPoint(x: box.minX + bar.midX, y: box.minY + bar.midY)

        var session = GanttDragSession(listingID: UUID(), index: 0, task: item, plot: box, press: press, kind: .shiftBody, span: span)
        let nextDay = try day(1)
        let prevDay = try day(-1)

        let rightUpdated = session.updateFourWay(to: CGPoint(x: press.x + dayWidth, y: press.y), period: period)
        let rightTarget = try #require(rightUpdated)
        #expect(rightTarget.deltaDays == 1)
        #expect(rightTarget.targetDay == nextDay)

        let leftUpdated = session.updateFourWay(to: CGPoint(x: press.x - dayWidth, y: press.y), period: period)
        let leftTarget = try #require(leftUpdated)
        #expect(leftTarget.deltaDays == -1)
        #expect(leftTarget.targetDay == prevDay)
    }

    @Test("四向命中区分条体/左把手/右把手/截止菱形，裁剪端与月刻度禁拖")
    func hitMapAndTargets() throws {
        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        let size = CGSize(width: 700, height: GanttUI.row)
        let item = PlanItem(title: "开发任务", planned: monday, due: try day(6), durationDays: 3)
        let span = try #require(GanttScheduleSpan.resolve(for: item, planned: monday, catalog: nil))

        let map = try #require(GanttFourWayHitMap(period: period, size: size, span: span, canMove: true, canMoveDue: true))
        let left = try #require(map.leftGrip)
        let right = try #require(map.rightGrip)
        let bar = try #require(map.barRect)
        let due = try #require(map.dueRect)

        #expect(map.hit(at: CGPoint(x: left.midX, y: left.midY)) == .resizeLeft)
        #expect(map.hit(at: CGPoint(x: right.midX, y: right.midY)) == .resizeRight)
        #expect(map.hit(at: CGPoint(x: bar.midX, y: bar.midY)) == .shiftBody)
        #expect(map.hit(at: CGPoint(x: due.midX, y: due.midY)) == .moveDue)

        // Month zoom must reject dragging.
        let monthPeriod = try GanttPeriod(focus: monday, zoom: .month, now: monday)
        #expect(GanttFourWayHitMap(period: monthPeriod, size: size, span: span, canMove: true, canMoveDue: true) == nil)

        // Clipped start disables left grip while retaining right grip.
        let clippedSpan = try #require(GanttScheduleSpan.resolve(for: PlanItem(title: "跨前", planned: try day(-2), durationDays: 5),
                                                                 planned: try day(-2), catalog: nil))
        let clippedMap = try #require(GanttFourWayHitMap(period: period, size: size, span: clippedSpan, canMove: true, canMoveDue: false))
        #expect(clippedMap.leftGrip == nil && clippedMap.rightGrip != nil)

        // Compute targets for all 4 modes.
        let shifted = GanttFourWayHitMap.computeTarget(kind: .shiftBody, span: span, draggedTo: try day(2))
        #expect(shifted.deltaDays == 2 && shifted.newDurationDays == 3 && !shifted.conflict)

        let leftResized = GanttFourWayHitMap.computeTarget(kind: .resizeLeft, span: span, draggedTo: try day(1))
        #expect(leftResized.targetDay == (try day(1)) && leftResized.newDurationDays == 2)

        let rightResized = GanttFourWayHitMap.computeTarget(kind: .resizeRight, span: span, draggedTo: try day(4))
        #expect(rightResized.newDurationDays == 5 && rightResized.deltaDays == 2)

        let badDue = GanttFourWayHitMap.computeTarget(kind: .moveDue, span: span, draggedTo: try day(-1))
        #expect(badDue.conflict == true)
    }

    @Test("本机四向保存（改工期、改截止、同步顺移截止）与 OmniFocus dueOnly/shiftBoth 协议校验")
    func localAndRemoteWritebackModes() async throws {
        let dueTime = try #require(calendar.date(bySettingHour: 17, minute: 30, second: 0, of: try day(4)))
        let planTime = try #require(calendar.date(bySettingHour: 9, minute: 15, second: 0, of: monday))

        try await isolated { store in
            let local = PlanItem(title: "本机交付", planned: monday, due: dueTime, durationDays: 2)
            try store.save(local, replacing: nil)
            let saved = try #require(store.items.first)

            // 1. Resize duration locally.
            let durMove = try GanttMove(item: saved, target: try day(3), version: store.generation,
                                        store: store, kind: .resizeRight, targetDurationDays: 4)
            try durMove.saveLocalDuration(days: 4, store: store)
            #expect(store.items.first?.durationDays == 4)

            // 2. Move due date locally preserving 17:30 clock.
            let current1 = try #require(store.items.first)
            let dueMove = try GanttMove(item: current1, target: try day(6), version: store.generation,
                                        store: store, kind: .moveDue)
            try dueMove.saveLocalDue(day: try day(6), store: store)
            let afterDue = try #require(store.items.first?.due)
            #expect(calendar.isDate(afterDue, inSameDayAs: try day(6)))
            #expect(PlanClock(date: afterDue) == PlanClock(hour: 17, minute: 30))

            // 3. Shift body with syncDue = true moves both planned (+2d) and due (+2d).
            let current2 = try #require(store.items.first)
            let shiftMove = try GanttMove(item: current2, target: try day(2), version: store.generation,
                                          store: store, kind: .shiftBody)
            try shiftMove.saveLocalShift(day: try day(2), syncDue: true, durationDays: nil,
                                         reason: "整体顺延", store: store)
            let shifted = try #require(store.items.first)
            #expect(shifted.planned == (try day(2)))
            #expect(shifted.due.map { calendar.isDate($0, inSameDayAs: try! day(8)) } == true)

            // 4. Remote dueOnly & shiftBoth OmniTaskChange validation.
            let rec = OmniPlanRecord(id: "r_gantt", title: "外部甘特", project: nil, tags: [],
                                     planned: planTime, due: dueTime, completed: nil, status: .open)
            let cat = OmniCatalog(folders: [], projects: [], taskIDs: ["r_gantt"], parents: [:], tags: [],
                                  plannedDates: ["r_gantt": planTime], displayOnly: [],
                                  completionStates: ["r_gantt": .init(repeating: false, past: false, modified: nil)])
            try store.mergeSnapshot(OmniSnapshot(items: [rec], catalog: cat), links: [], at: monday)
            let remoteItem = try #require(store.items.first { $0.remoteID == "r_gantt" })

            let rDueMove = try GanttMove(item: remoteItem, target: try day(6), version: store.generation,
                                         store: store, kind: .moveDue)
            let dueDraft = try rDueMove.remoteDueDraft(day: try day(6), store: store)
            let dueChange = try dueDraft.change()
            #expect(dueChange.rescheduleMode == .dueOnly)

            let rBothMove = try GanttMove(item: remoteItem, target: try day(2), version: store.generation,
                                          store: store, kind: .shiftBody)
            let bothDraft = try rBothMove.remoteShiftBothDraft(day: try day(2), store: store)
            let bothChange = try bothDraft.change()
            #expect(bothChange.rescheduleMode == .shiftBoth)
        }
    }
}
