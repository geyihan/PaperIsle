import SwiftUI
import IslePlanning

/// Shared UI labels, icons, and terminology for cycle goals and archive views.
/// Standalone cycle goal navigation has been retired while existing tasks and
/// goal archives remain preserved.
enum GoalsUI {
    static let icon = "target"

    static let createCycle = "创建周期"
    static let useTwelveWeekTemplate = "使用 12 周模板"
    static let continueFromHistory = "从历史继续"
    static let noHistoryExplanation = "尚无已归档或待复盘的历史周期。完成一轮周期归档后，可从历史继承目标与未完成任务。"

    // Distinct terminology enforced across UI (Section 02)
    static let cycleGoalLabel = "周期目标"
    static let projectWeeklyEffortLabel = "项目周投入"
    static let weekFocusLabel = "本周重点"
    static let weekCommitmentLabel = "本周承诺"

    enum SubTab: String, CaseIterable, Identifiable, Sendable {
        case overview = "目标概览"
        case roadmap = "周期规划"
        case review = "周期复盘"
        case history = "历史周期"

        var id: Self { self }

        var icon: String {
            switch self {
            case .overview: "target"
            case .roadmap: "calendar.badge.clock"
            case .review: "chart.bar.doc.horizontal"
            case .history: "clock.arrow.circlepath"
            }
        }
    }
}
