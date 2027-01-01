import SwiftUI
import IsleCore
import IslePlanning

struct GoalCommitmentChange: Identifiable {
    enum Kind { case delivery, replacement }
    let commitment: GoalWeekCommitment
    let kind: Kind
    var id: UUID { commitment.id }
}

struct GoalCommitmentChangeSheet: View {
    private enum Copy {
        static let width: CGFloat = 460
        static let delivery = "阶段验收"
        static let replacement = "调整本周行动"
        static let reason = "调整原因"
        static let evidence = "验收依据"
        static let invalidTime = Problem("交付时间须在确认后、实际截止前，且不能晚于现在。")
        static let closed = Problem("本周已结束或已结算，请重新核对。")
    }

    @ObservedObject var model: Workspace
    @ObservedObject var planStore: PlanStore
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    let readout: GoalWeekReadout
    let action: GoalCommitmentChange
    let onSaved: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var occurredAt = Date.now
    @UIState private var reason = ""
    @UIState private var replacementID: UUID?
    @UIState private var error: String?

    private var original: GoalWeekCommitment { action.commitment }
    private var isDelivery: Bool { action.kind == .delivery }
    private var stop: Date { min(original.effectiveEnd, cycle.endedEarlyAt ?? original.effectiveEnd) }

    /// Limit replacement to an accessible, unfinished action already associated
    /// with this goal. Re-resolve the selection before handing the draft to the store.
    private var candidates: [PlanItem] {
        let existing = goalStore.commitments(in: cycle.id, weekIndex: original.weekIndex)
        return goalStore.links(for: cycle.id).compactMap { link -> PlanItem? in
            guard link.goalID == original.goalID,
                  let item = readout.visibleTasks[link.taskID], item.isUnfinished,
                  link.reviewIdentity == item.reviewIdentity,
                  link.origin == GoalStore.sourceOrigin(for: item.origin),
                  !existing.contains(where: {
                      $0.origin == link.origin && $0.reviewIdentity == link.reviewIdentity
                  }) else { return nil }
            return item
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(isDelivery ? Copy.delivery : Copy.replacement).font(.title3.weight(.semibold))
            if let task = readout.task(for: original) {
                Text(verbatim: task.title).font(.headline)
            }
            if isDelivery {
                if case .stageDelivery(let criteria, _) = original.condition {
                    Text(verbatim: criteria).font(.callout)
                }
                DatePicker("实际交付时间", selection: $occurredAt, displayedComponents: [.date, .hourAndMinute])
                    .environment(\.timeZone, TimeZone(identifier: cycle.timeZoneID) ?? .current)
                Text("按 \(cycle.timeZoneID) 记录。验收只影响本阶段，不会完成整项任务。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            } else {
                Picker("替换行动", selection: $replacementID) {
                    Text("仅记录方向调整").tag(UUID?.none)
                    ForEach(candidates) { item in
                        Text(verbatim: item.title).tag(UUID?.some(item.id))
                    }
                }
                Text("原承诺保留在分母中。替换行动按任务完成核对，仅列为额外贡献。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            TextField(isDelivery ? Copy.evidence : Copy.reason, text: $reason)
                .textFieldStyle(.roundedBorder)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isDelivery ? "确认验收通过" : "保存调整", action: save)
                    .mistPrimaryAction().disabled(reason.clean.isEmpty)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: Copy.width)
        .onAppear {
            let now = goalStore.clock()
            occurredAt = now < stop ? now : original.effectiveStart
        }
    }

    private func save() {
        do {
            try readout.key.validate(model: model, store: planStore, goalStore: goalStore, cycle: cycle)
            let now = goalStore.clock()
            guard cycle.status != .archived, now >= original.effectiveStart,
                  goalStore.settlement(in: cycle.id, weekIndex: original.weekIndex) == nil,
                  readout.task(for: original) != nil else { throw Copy.closed }
            let note = try GoalCyclePolicy.validateSingleLine(reason, field: isDelivery ? Copy.evidence : Copy.reason,
                                                              limit: GoalCyclePolicy.maxShortText)
            if isDelivery {
                guard case .stageDelivery = original.condition, occurredAt >= original.effectiveStart,
                      occurredAt < stop, occurredAt <= now else { throw Copy.invalidTime }
                let evidence = GoalStageDeliveryEvidence(occurredAt: occurredAt, recordedAt: now,
                                                         verdict: .passed, summary: note, sourceOrigin: original.origin)
                try goalStore.recordStageDelivery(commitmentID: original.id, evidence: evidence,
                                                  expectedRevision: readout.key.goals)
                onSaved("阶段交付已验收。")
            } else {
                guard now < stop, original.status == .active else { throw Copy.closed }
                var draft: GoalCommitmentDraftItem?
                if let replacementID {
                    guard let item = candidates.first(where: { $0.id == replacementID }) else {
                        throw GoalCyclePolicy.archiveStale
                    }
                    draft = GoalCommitmentDraftItem(goalID: original.goalID, taskID: item.id,
                        reviewIdentity: item.reviewIdentity, origin: GoalStore.sourceOrigin(for: item.origin),
                        remoteID: item.remoteID, repeatSeriesID: item.localRepeat?.seriesID)
                }
                try goalStore.replaceCommitmentMidWeek(originalCommitmentID: original.id,
                    replacementDraft: draft, reason: note, tasks: readout.snapshots, expectedRevision: readout.key.goals)
                onSaved("已记录方向调整，原承诺仍计入本周分母。")
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
