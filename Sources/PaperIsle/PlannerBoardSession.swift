import Foundation
import Observation
import IsleCore

enum PlannerCardUI {
    static let locateBoard = "在任务看板中定位"
    static let locateQuadrant = "在四象限中定位"
    static let boardMissing = "看板位置暂不可用，原有任务和分级保持不变。"
    static let priorityMissing = "暂时无法读取分级，请在四象限中核对。"
    static let restore = "恢复自动归列"
    static let setup = "设置四象限"
    static let newTask = "新建任务"
    static let onlyGrade = "仅分级，不排日期"
    static let scheduleToday = "安排今天"
    static let scheduleDay = "安排在所选日期"
    static let changeDay = "选择日期…"
    static let checkZone = "原时区排期，需核对"
    static let checkOriginal = "请在任务详情核对现有排期和实际投入。"
    static let finishExternal = "确认在 OmniFocus 完成任务？"
    static let reopenExternal = "确认在 OmniFocus 重新打开任务？"
    static let confirm = "确认"
    static let add = "plus"
    static let actionMenu = "卡片操作"
    static let arrow = "arrow.up.right"
    static let manual = "手动固定"
    static let unavailable = "无法定位该次任务，可能已变更或不在当前范围内。"
    static let destination = "任务已创建，但原列已变化或已满，保留自动归列。"
    static let restoreFilter = "返回原筛选"
    static let locating = "定位任务"
    static let amount = "总估时 "
    static let priority = "调整象限"
    static let unavailableSymbol = "exclamationmark.triangle"
    static let noPriority = "未分级"
    static let minimumRefresh: TimeInterval = 0.25
}

/// A cross-view target is an execution. A recurring task can keep its task ID
/// after advancing, so a bare task ID must never focus its successor.
struct PlannerCardTarget: Equatable, Sendable {
    let id: UUID
    let execution: UUID
    init(_ item: PlanItem) {
        id = item.id
        execution = item.reviewIdentity
    }

    func matches(_ item: PlanItem) -> Bool {
        id == item.id && execution == item.reviewIdentity
    }
}

/// Ephemeral, scoped to a single PlanCenter. No item, title, grant or archive
/// snapshot survives in the navigation state. Normal switching preserves both
/// cursors. Explicit location can temporarily relax a view's local filters.
@MainActor @Observable
final class PlannerBoardSession {
    struct Board {
        var period = TaskBoardPeriod()
        var query = ""
        var goalFilterID: UUID?
        var weekScope: TaskBoardProjection.WeekScope = .all
        var top = [TaskBoardLane?: UUID]()
        var target: PlannerCardTarget?
        var time = Date()
        var zone = TimeZone.current

        // Resolve the day before SwiftUI initializes the board's local cursor.
        func periodAtEntry(now: Date, zone newZone: TimeZone, locating: Bool) -> TaskBoardPeriod {
            let previous = locating && target != nil ? Date.distantPast : time
            return period.refreshed(from: previous, zone: zone, to: now, zone: newZone)
        }
    }

    struct Quadrants {
        var query = ""
        var railQuery = ""
        var selected: PlanQuadrant = .q1
        var railOpen = false
        var display: PlanQuadrantConfig?
        var period: TaskBoardPeriod?
        var positions = [PlanQuadrant?: PlanQuadrantCard.Position]()
        var target: PlannerCardTarget?
        var time = Date()
        var zone = TimeZone.current

        func configuration(over saved: PlanQuadrantConfig?) -> PlanQuadrantConfig? {
            guard let saved, let display, saved.tagIDs == display.tagIDs,
                  saved.parentTagID == display.parentTagID else { return saved }
            var merged = saved
            merged.groupMode = display.groupMode
            merged.horizon = display.horizon
            merged.showCompleted = display.showCompleted
            merged.hideUnavailable = display.hideUnavailable
            merged.showUnassignedRail = display.showUnassignedRail
            return merged
        }

        mutating func setRange(_ next: TaskBoardPeriod, saved: PlanQuadrantConfig?) {
            if next.subset == .unscheduled {
                period = nil
                display = configuration(over: saved)
                display?.horizon = .noDate
            } else {
                period = next
            }
        }
    }

    struct Creation {
        let lane: TaskBoardLane
        let revision: UUID?
    }
    var continuing = false
    var creation: Creation?
    var created: PlannerCardTarget?
    var board = Board()
    var quadrants = Quadrants()
    private(set) var previousBoard: Board?
    private(set) var previousQuadrants: Quadrants?

    func locateOnBoard(_ card: TaskBoardScope.Card, now: Date) throws {
        guard !card.closedProject, !card.isHistorical,
              let period = PlannerCardLocator.period(for: card, preferred: board.period, now: now)
        else { throw TaskBoardPolicy.stale }
        if previousBoard == nil { previousBoard = board }
        board = Board(period: period, target: PlannerCardTarget(card.item), time: now)
    }

    func locateInQuadrants(_ item: PlanItem, grade: PlanQuadrant?, config: PlanQuadrantConfig) {
        if previousQuadrants == nil { previousQuadrants = quadrants }
        var display = config
        display.horizon = .allActive
        display.hideUnavailable = false
        if item.status == .done { display.showCompleted = true }
        if grade == nil { display.showUnassignedRail = true }
        quadrants = Quadrants(selected: grade ?? .q1, railOpen: grade == nil, display: display,
                              target: PlannerCardTarget(item))
    }

    func restoreBoard() {
        if let previousBoard { board = previousBoard }
        previousBoard = nil
    }

    func restoreQuadrants() {
        if let previousQuadrants { quadrants = previousQuadrants }
        previousQuadrants = nil
    }

    func refreshDates(now: Date, zone: TimeZone) {
        func refresh(_ value: inout Board, locating: Bool) {
            value.period = value.periodAtEntry(now: now, zone: zone, locating: locating)
            value.time = now
            value.zone = zone
        }
        func update(_ value: inout Quadrants) {
            value.period = value.period?.refreshed(from: value.time, zone: value.zone, to: now, zone: zone)
            value.time = now
            value.zone = zone
        }
        refresh(&board, locating: previousBoard != nil)
        update(&quadrants)
        // A highlight left by creation is not an explicit cross-view location.
        if var prior = previousBoard { refresh(&prior, locating: false); previousBoard = prior }
        if var prior = previousQuadrants { update(&prior); previousQuadrants = prior }
    }
}

/// The same scope and column positions as the actual board, without a second
/// independent classification rule or any period totals.
struct PlannerLaneIndex: Sendable {
    let scope: TaskBoardScope
    let snapshot: TaskBoardArchive.Snapshot
    let projection: TaskBoardProjection

    let access: GanttMove.Access

    init(archive: TaskBoardArchive, scope: TaskBoardScope, catalog: OmniCatalog? = nil, items: [PlanItem] = []) throws {
        self.scope = scope
        access = GanttMove.Access(catalog: scope.enabled ? catalog : nil, items: items)
        snapshot = try archive.read()
        projection = try TaskBoardProjection(scope: scope, state: snapshot.state)
    }

    func card(for item: PlanItem) -> TaskBoardScope.Card? {
        guard scope.visible.contains(item.reviewIdentity), let card = scope.cards[item.reviewIdentity],
              card.item == item, !card.isHistorical, !card.closedProject else { return nil }
        return card
    }

    func title(for card: TaskBoardScope.Card) -> String? {
        if card.finished { return TaskBoardPolicy.finished }
        guard let lane = projection.location[card.id] else { return nil }
        return snapshot.state.columns.first { $0.id == lane }?.title
    }
}
