import Foundation
import SwiftUI
import IsleCore
import OSLog

struct WeekConfirmationContext {
    let store: PlanStore
    let omniEnabled: Bool
    var model: Workspace? = nil
}

struct WeekConfirmationButton: View {
    private enum UI {
        static let confirm = "确认周计划", done = "已确认", close = "关闭"
        static let heading = "整周计划", action = "按此计划复盘", cancel = "继续编排"
        static let help = "核对整周计划和复盘依据"
        static let scope = "按设置中的工作范围确认整周任务，包含当前筛选隐藏的项目。"
        static let explanation = "每周只确认一次。之后仍可调整排期，复盘会标出变化。首次估时和实际用时保留。"
        static let saved = "周复盘将以确认时的安排为准。周概览仍显示当前排期。"
        static let error = "暂时无法核对周计划，原记录已保留。"
        static let width: CGFloat = 324
        static func tasks(_ value: WeekPlanConfirmation) -> String {
            "\(value.count) 项 · 已知安排 \(PlanTimeModel.formatMinutes(value.minutes))"
        }
        static func unknown(_ count: Int) -> String { "\(count) 项未估时，未计入时长" }
        static func period(_ date: Date) -> String { WeekPolicy.key(date) + " 起" }
    }

    @ObservedObject var store: PlanStore
    let start: Date
    let omniEnabled: Bool
    var model: Workspace? = nil
    @UIState private var visible = false
    @UIState private var preview: WeekPlanConfirmation?
    @UIState private var confirmed: Date?
    @UIState private var problem: String?

    var body: some View {
        Button(confirmed == nil ? UI.confirm : UI.done, action: prepare)
            .buttonStyle(.plain)
            .foregroundStyle(confirmed == nil ? WeekPlanStyle.running : WeekPlanStyle.done)
            .help(UI.help)
            .popover(isPresented: $visible) { overview }
            .onChange(of: visible) { _, open in if !open { preview = nil } }
            .onChange(of: store.generation) { _, _ in visible = false }
            .onChange(of: omniEnabled) { _, _ in visible = false }
            .task(id: start) {
                let archive = WeekBaselineArchive(home: store.reportHome)
                let anchor = start
                let worker = Task.detached(priority: .utility) { () -> Date? in
                    guard let entry = try? archive.read().history.baseline(for: anchor),
                          entry.isConfirmed else { return nil }
                    return entry.capturedAt
                }
                let saved = await withTaskCancellationHandler(operation: { await worker.value },
                                                               onCancel: { worker.cancel() })
                if !Task.isCancelled, confirmed == nil { confirmed = saved }
            }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.heading).font(.headline)
                Spacer()
                Text(UI.period(start)).foregroundStyle(Ink.secondary)
            }
            if let problem {
                Text(problem).foregroundStyle(WeekPlanStyle.amber)
            } else if let preview {
                Text(UI.tasks(preview)).font(.title3.weight(.semibold)).monospacedDigit()
                if preview.missing > .zero {
                    Text(UI.unknown(preview.missing)).foregroundStyle(WeekPlanStyle.amber)
                }
                if let date = preview.firstCapturedAt, date != preview.confirmedAt {
                    Text(WeekVariance.Copy.baseline(date, zone: TimeZone.current.identifier))
                        .foregroundStyle(Ink.secondary)
                }
                if let confirmed {
                    Text(WeekVariance.Copy.baseline(confirmed, zone: TimeZone.current.identifier, confirmed: true))
                        .foregroundStyle(WeekPlanStyle.done)
                }
                Text(UI.scope).foregroundStyle(Ink.secondary)
                Text(confirmed == nil ? UI.explanation : UI.saved)
            }
            Divider()
            HStack {
                Spacer()
                if let preview, confirmed == nil, problem == nil {
                    Button(UI.cancel) { visible = false }
                    Button(UI.action) { commit(preview) }.mistPrimaryAction()
                } else {
                    Button(UI.close) { visible = false }
                }
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .frame(width: UI.width).padding(WeekPlanStyle.dayTop)
    }

    private func prepare() {
        problem = nil
        preview = nil
        do {
            let candidate = try store.previewWeekConfirmation(focus: start, omniEnabled: omniEnabled)
            confirmed = candidate.confirmedAt
            preview = candidate
        } catch {
            problem = (error as? Problem)?.message ?? UI.error
            PlanArchivePolicy.log.notice("Weekly confirmation preview unavailable")
        }
        visible = true
    }

    private func commit(_ value: WeekPlanConfirmation) {
        do {
            confirmed = try store.confirmWeek(value, omniEnabled: omniEnabled)
        } catch {
            problem = (error as? Problem)?.message ?? UI.error
            PlanArchivePolicy.log.notice("Weekly confirmation rejected. Original retained")
        }
    }
}
