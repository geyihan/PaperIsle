import Foundation
import CoreTransferable
import UniformTypeIdentifiers
import IsleCore

extension UTType {
    static let paperIslePlanSchedule = UTType(exportedAs: "local.paperisle.mac.plan-schedule")
}

/// Version-guarded drag payload used in week view and backlog rail.
/// Stale payloads whose `storeGeneration` no longer matches are rejected on drop.
struct PlanDragPayload: Codable, Equatable, Sendable, Transferable {
    let sessionID: UUID
    let storeGeneration: UUID
    let taskID: UUID
    let fromBacklog: Bool
    /// Set only by a visible segment in the weekly time grid.
    var partID: UUID? = nil

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .paperIslePlanSchedule)
    }
}

struct WeekDragProposal: Identifiable, Equatable, Sendable {
    let id = UUID()
    let item: PlanItem
    let targetDay: Date
    let fromBacklog: Bool
    let version: UUID

    var defaultReason: String { fromBacklog ? "周视图排期" : "周内调整" }

    static func validate(
        payload: PlanDragPayload,
        targetDay: Date,
        items: [PlanItem],
        currentGeneration: UUID,
        access: GanttMove.Access
    ) throws -> WeekDragProposal? {
        guard payload.storeGeneration == currentGeneration, payload.partID == nil else { throw PlanArchivePolicy.stale }
        try PlanPolicy.validateDate(targetDay)
        guard let item = items.first(where: { $0.id == payload.taskID }) else { throw PlanArchivePolicy.stale }
        guard item.scheduleParts == nil else { throw PlanArchivePolicy.editParts }
        let eligible = payload.fromBacklog ? access.canSchedule(item) : access.canMove(item)
        guard eligible else { throw Problem("此任务不支持直接拖拽改期。") }
        let day = PlanPolicy.calendar.startOfDay(for: targetDay)
        try PlanPolicy.validateDate(day)
        if let current = item.planned, PlanPolicy.calendar.isDate(current, inSameDayAs: day) {
            return nil
        }
        if PlanDeadline.conflicts(day: day, due: item.due) {
            throw PlanDeadline.exceeded
        }
        return WeekDragProposal(item: item, targetDay: day, fromBacklog: payload.fromBacklog, version: currentGeneration)
    }
}
