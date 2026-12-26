import SwiftUI
import IsleCore

struct DayEveningSheet: View {
    let model: Workspace
    @ObservedObject var store: PlanStore
    let today: Date
    let filter: PlanFilter
    private var catalog: OmniCatalog? { model.omniEnabled ? store.catalog : nil }
    @UIState private var batch: OmniBatch?
    let canOpenWorkDay: Bool
    let openWorkDayReport: () -> Void
    let finish: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var error: String?
    @UIState private var message: String?
    @UIState private var completion: OmniEveningCompletion?
    @UIState private var saving = false

    private var summary: DayRoutineModel.EveningSnapshot {
        (try? DayRoutineModel.eveningSummary(
            in: store.items, today: today, catalog: catalog,
            preferences: store.preferences, filter: filter
        )) ?? DayRoutineModel.EveningSnapshot(
            completedToday: [], remainingToday: [],
            totalEstimatedMinutes: 0, totalActualMinutes: 0
        )
    }

    private var tomorrow: Date {
        let start = PlanPolicy.calendar.startOfDay(for: today)
        return PlanPolicy.calendar.date(byAdding: .day, value: 1, to: start) ?? start
    }

    private var nextMonday: Date {
        DayRoutineModel.nextMonday(after: today)
    }

    var body: some View {
        let data = summary
        VStack(spacing: .zero) {
            HStack {
                Label("今日收尾", systemImage: "moon.stars").font(.title3.weight(.semibold))
                Spacer()
                Text(today.formatted(Desktop.dateFormat)).foregroundStyle(Ink.secondary)
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                    // Completion & time summary card
                    HStack(spacing: PlannerLayout.gap) {
                        statBlock("今日已完成", "\(data.completedToday.count) 项", tone: Ink.completion)
                        statBlock("剩余未完", "\(data.remainingToday.count) 项",
                                  tone: data.remainingToday.isEmpty ? Ink.secondary : PlanCalendarLayout.amber)
                        statBlock("预计耗时", PlanTimeModel.formatHours(data.totalEstimatedMinutes), tone: Ink.primary)
                        statBlock("专注实际用时", PlanTimeModel.formatHours(data.totalActualMinutes), tone: Ink.accent)
                    }
                    .padding(MistLayout.interval)
                    .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))

                    if !data.remainingToday.isEmpty {
                        HStack {
                            Text("今日剩余未完任务").font(.headline)
                            Spacer()
                            Menu("仅本机批量调整") {
                                Button("全部移至明天") { moveAllRemaining(to: tomorrow, reason: "今日收尾顺延至明天") }
                                Button("全部移至下周一") { moveAllRemaining(to: nextMonday, reason: "今日收尾顺延至下周一") }
                                Button("移回未排期") { moveAllRemaining(to: nil, reason: "今日收尾移回未排期") }
                            }.fixedSize()
                            if model.omniEnabled, data.remainingToday.contains(where: { $0.origin == .omniFocus }) {
                                Menu("写回 OmniFocus…") {
                                    Button("移至明天…") { preview(data.remainingToday, to: tomorrow) }
                                    Button("移至下周一…") { preview(data.remainingToday, to: nextMonday) }
                                }.fixedSize().disabled(model.omniRefresh.requiresRefresh)
                            }
                        }

                        ForEach(data.remainingToday) { item in
                            let tomorrowConflict = PlanDeadline.conflicts(day: tomorrow, due: item.due)
                            HStack(spacing: MistLayout.gap) {
                                if item.origin != .omniFocus {
                                    Button { markDone(item) } label: {
                                        Image(systemName: "circle").foregroundStyle(Ink.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("标为已完成")
                                } else if model.omniEnabled {
                                    Button("外部完成…") {
                                        completion = OmniEveningCompletion(item: item, version: store.generation,
                                                                            day: today, filter: filter)
                                    }.disabled(model.omniRefresh.requiresRefresh)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: item.title).font(.callout.weight(.medium))
                                    if tomorrowConflict {
                                        Text("移至明天将超过截止日，请手动处理")
                                            .font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                                    }
                                }
                                Spacer()
                                Button("本机移至明天") { moveSingle(item, to: tomorrow, reason: "今日收尾顺延") }
                                    .disabled(tomorrowConflict)
                                Button("本机未排期") { moveSingle(item, to: nil, reason: "今日收尾移回未排期") }
                            }
                            .padding(MistLayout.gap)
                            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                        }
                    } else {
                        BlankState(symbol: "checkmark.circle", title: "今日计划已全部清零", detail: "可以生成今日工作日报归档成果。")
                    }
                }
                .padding(PlannerLayout.margin)
            }
            .background(Ink.paper)

            Divider()
            HStack(spacing: MistLayout.interval) {
                if saving { ProgressView().controlSize(.small) }
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).lineLimit(2)
                } else if let message {
                    Text(message).font(.callout).foregroundStyle(Ink.accent).lineLimit(2)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("生成今日工作日报") {
                    dismiss()
                    openWorkDayReport()
                }
                .mistPrimaryAction()
                .disabled(!canOpenWorkDay)
                .help(canOpenWorkDay ? "基于当前范围打开工作日报预览" : WorkDayInput.unavailable.message)
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: 54)
        }
        .frame(width: 680, height: 480)
        .mistSheet().foregroundStyle(Ink.primary)
        .disabled(saving).interactiveDismissDisabled(saving)
        .sheet(item: $batch) { draft in
            OmniBatchPreview(model: model, batch: draft) { result in
                message = "已核实 \(result.verified) 项外部改期。"
                error = result.complete ? nil : OmniBatch.Policy.unknown
            }
        }
        .alert("在 OmniFocus 中标记完成？", isPresented: Binding(get: { completion != nil },
            set: { if !$0 { completion = nil } }), presenting: completion) { request in
                Button("取消", role: .cancel) {}
                Button("确认完成") { complete(request) }
        } message: { request in
            Text(verbatim: request.item.title + "\n只提交此项的完成状态。OmniFocus 可能联动完成上级任务。")
        }
    }

    private func preview(_ items: [PlanItem], to day: Date) {
        error = nil
        do {
            let choices = items.filter { $0.origin == .omniFocus }.map { ($0, day) }
            batch = try OmniBatch(choices: choices, filter: filter, store: store)
        } catch { self.error = error.localizedDescription }
    }

    private func complete(_ request: OmniEveningCompletion) {
        guard !saving else { return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                let form = try request.draft(store: store)
                let result = try await model.omniWrites.apply(form, store: store, sync: model.omniRefresh,
                    preferences: { model.extensions }, writer: .init(), reader: .init(), links: model.verifiedOmniLinks)
                switch result {
                case .saved: message = "OmniFocus 已核实完成。"
                case .needsRefresh(let warning): error = warning
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func statBlock(_ title: String, _ value: String, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(Ink.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(tone)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func markDone(_ item: PlanItem) {
        error = nil
        do {
            let next = try PlanWorkflow.updating(item, status: .done)
            try store.save(next, replacing: item)
            message = "已完成「\(item.title)」。"
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func moveSingle(_ item: PlanItem, to target: Date?, reason: String) {
        error = nil
        do {
            _ = try store.quickMove(item, to: target, reason: reason, version: store.generation)
            message = target == nil ? "已移回未排期。" : "已移至 \(target!.formatted(Desktop.dateFormat))。"
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func moveAllRemaining(to target: Date?, reason: String) {
        error = nil
        let remaining = summary.remainingToday
        var updates = [(before: PlanItem, after: PlanItem, reason: String)]()
        var skipped = 0
        for item in remaining {
            if let target, PlanDeadline.conflicts(day: target, due: item.due) {
                skipped += 1
                continue
            }
            var next = item
            next.planned = target.map(PlanPolicy.calendar.startOfDay)
            if next.planned == nil { next.plannedClock = nil }
            updates.append((item, next, reason))
        }
        guard !updates.isEmpty else {
            error = skipped > 0 ? "剩余任务均与目标日期存在截止冲突，请逐项处理。" : nil
            return
        }
        do {
            try store.commitBatch(updates, version: store.generation)
            let suffix = skipped > 0 ? "（跳过 \(skipped) 项截止冲突）" : ""
            let msg = "已移动 \(updates.count) 项任务\(suffix)。"
            message = msg
            if skipped == 0 { finish(msg) }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
