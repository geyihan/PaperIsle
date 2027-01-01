import SwiftUI
import IslePlanning

/// Centralized UI labels, icons, shortcuts, and optional entry visibility
/// toggle for native goal management. Hiding the entry only hides display
/// and never deletes goal archives or impacts ordinary tasks/timers/reports (Section 01/02).
enum GoalsUI {
    static let title = "目标"
    static let fullTitle = "周期目标"
    static let icon = "target"
    static let shortcut = "目标 ⌥⌘6"
    static let key: KeyEquivalent = "6"
    static let entryVisibleKey = "PaperIsle.goals.entryVisible"
    static let entryDefault = true
    static let sidebarPinKey = "PaperIsle.goals.sidebarPinned"
    static let sidebarPinDefault = false
    static let sidebarPinTitle = "在主页侧栏固定「目标」"
    static let sidebarToggleTitle = "显示「目标」入口"
    static let sidebarToggleHint = "隐藏目标入口只收起展示，原有任务、计时和报告不受影响。"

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

struct GoalsEntryOptionToggle: View {
    @AppStorage(GoalsUI.entryVisibleKey) private var entryVisible = GoalsUI.entryDefault
    @AppStorage(GoalsUI.sidebarPinKey) private var sidebarPinned = GoalsUI.sidebarPinDefault

    var body: some View {
        Toggle(GoalsUI.sidebarToggleTitle, isOn: $entryVisible)
            .help(GoalsUI.sidebarToggleHint)
        Toggle(GoalsUI.sidebarPinTitle, isOn: $sidebarPinned)
            .disabled(!entryVisible)
    }
}
