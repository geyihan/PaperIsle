import SwiftUI
import IsleCore

/// Compact 280–300 pt side rail mounted alongside the main workspace in Focus Mode.
/// Reuses the main reader and multi-tab writing workspace on the right without
/// closing existing tabs or triggering global refreshes on timer ticks.
struct FocusSplitRail: View {
    @ObservedObject var model: Workspace
    @Bindable var session: FocusSessionState
    @UIState private var confirmExit = false
    @UIState private var saveFailure: String?
    @UIState private var pickingDocument = false
    @UIState private var notice: String?

    private var item: PlanItem? {
        model.plans.items.first { $0.id == session.taskID && !$0.missing && $0.reviewIdentity == session.reviewIdentity }
    }

    private var subtasks: [PlanItem] {
        guard let item else { return [] }
        if item.origin == .local {
            return model.plans.items.filter { $0.localParentID == item.id && !$0.missing && $0.status.countsAsWork }
        }
        if item.origin == .omniFocus, let remoteID = item.remoteID, let catalog = model.plans.catalog {
            let childIDs = Set(catalog.parents.compactMap { $0.value == remoteID ? $0.key : nil })
            return model.plans.items.filter { $0.remoteID.map(childIDs.contains) == true && !$0.missing }
        }
        return []
    }

    var body: some View {
        Group {
            if session.collapsed { collapsedStrip }
            else { expandedRail }
        }
        .alert("专注记录尚未保存", isPresented: Binding(get: { saveFailure != nil },
                                                     set: { if !$0 { saveFailure = nil } })) {
            Button("保留并继续编辑", role: .cancel) {}
            Button("放弃本次记录并返回", role: .destructive) { model.endFocusSession(reopenPlanner: true) }
        } message: {
            Text(saveFailure ?? "")
        }
        .confirmationDialog(
                    "记录本次专注用时？",
                    isPresented: $confirmExit,
                    titleVisibility: .visible
                ) {
                    Button("累加 +\(session.pendingMinutes) 分钟并返回计划") {
                        saveFocusTimeAndExit(recordTime: true)
                    }
                    Button("不记录，直接返回计划") {
                        saveFocusTimeAndExit(recordTime: false)
                    }
                    Button("继续专注", role: .cancel) {}
                } message: {
                    Text("实际用时仅保存在纸屿本机，不会覆盖预计时长或写回 OmniFocus。")
                }
    }

    private var collapsedStrip: some View {
        VStack(spacing: MistLayout.interval) {
            IconButton("sidebar.left", "展开专注栏") { session.collapsed = false }
            Text(FocusTimerMath.formatClock(session.displayedSeconds))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(session.running ? Ink.accent : Ink.secondary)
            Spacer()
            IconButton("arrow.uturn.left", "返回计划中心") { requestExit() }
        }
        .padding(.vertical, MistLayout.interval)
        .frame(width: 44)
        .frame(maxHeight: .infinity)
        .background(Ink.sidebar)
    }

    private var expandedRail: some View {
        VStack(spacing: .zero) {
            HStack(spacing: MistLayout.gap) {
                Label("专注模式", systemImage: "scope")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Ink.accent)
                Spacer()
                IconButton("sidebar.left", "折叠专注栏") { session.collapsed = true }
            }
            .padding(.horizontal, MistLayout.interval)
            .frame(height: 44)
            .background(Ink.chrome)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    if let message = session.message {
                        Label(message, systemImage: "timer").font(.callout).foregroundStyle(Ink.accent)
                    }
                    if session.sleepSeconds > .zero {
                        VStack(alignment: .leading, spacing: MistLayout.gap) {
                            Text("休眠 \(FocusTimerMath.formatClock(session.sleepSeconds))，是否计入本轮？")
                            HStack {
                                Button("计入") { session.resolveSleep(include: true) }
                                Button("不计入") { session.resolveSleep(include: false) }
                            }
                        }
                        .font(.callout)
                    }
                    if let item {
                        taskHeader(item)
                        AwaitButton(model: model, item: item)
                            .disabled(session.running || session.hasPendingDraft)
                        timerCard(item)
                        documentSection(item)
                        if !subtasks.isEmpty { subtasksSection }
                        noteSection(item)
                    } else {
                        Text("任务已移除或换期。可先复制本次备注。")
                        Text("待记录 \(session.pendingMinutes) 分钟").font(.caption)
                        TextEditor(text: $session.noteDraft)
                    }
                    if let notice {
                        Text(notice).font(.caption).foregroundStyle(Ink.accent)
                    }
                }
                .padding(MistLayout.interval)
            }

            Divider()
            HStack {
                Button { requestExit() } label: {
                    Label("返回计划中心", systemImage: "chevron.left")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
            }
            .padding(MistLayout.interval)
            .background(Ink.chrome)
        }
        .frame(width: 288)
        .frame(maxHeight: .infinity)
        .background(Ink.sheet)
        .foregroundStyle(Ink.primary)
    }

    private func taskHeader(_ item: PlanItem) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            HStack(alignment: .top, spacing: MistLayout.gap) {
                if item.origin != .omniFocus {
                    Button { toggleLocalStatus(item) } label: {
                        Image(systemName: item.status == .done ? "checkmark.circle.fill" : (item.status == .doing ? "circle.lefthalf.filled" : "circle"))
                            .font(.title3)
                            .foregroundStyle(item.status == .done ? Ink.completion : Ink.accent)
                    }
                    .buttonStyle(.plain)
                }
                Text(verbatim: item.title)
                    .font(.headline)
                    .strikethrough(item.status == .done)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: MistLayout.gap) {
                if let est = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: model.omniEnabled ? model.plans.catalog : nil) {
                    Text("预计 \(PlanTimeModel.formatMinutes(est))")
                        .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
                if let actual = item.actualMinutes {
                    Text("已累计 \(PlanTimeModel.formatMinutes(actual))")
                        .font(.caption.monospacedDigit()).foregroundStyle(Ink.accent)
                }
                if let due = item.due {
                    Text("截止 \(due.formatted(Desktop.dateFormat))")
                        .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
            }
        }
    }

    private func timerCard(_ item: PlanItem) -> some View {
        let est = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: model.omniEnabled ? model.plans.catalog : nil)
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(FocusTimerMath.formatClock(session.displayedSeconds))
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(session.running ? Ink.accent : Ink.primary)
                Spacer()
                Button(session.running ? "暂停" : (session.countdownFinished ? "下一轮" : "开始")) {
                    if session.running { session.pause() }
                    else {
                        if session.countdownFinished { session.nextRound() }
                        session.start()
                    }
                }
                .mistPrimaryAction().disabled(session.sleepSeconds > .zero)
            }
            if session.bankedSeconds > .zero {
                Text("本次累计 \(FocusTimerMath.formatClock(session.pendingSeconds))")
                    .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
            }
            HStack(spacing: MistLayout.compact) {
                modeChip("正计时", active: session.mode == .stopwatch) { session.reset(to: .stopwatch) }
                modeChip("\(FocusPolicy.defaultRound)m", active: session.mode == .countdown(minutes: FocusPolicy.defaultRound)) { session.reset(to: .countdown(minutes: FocusPolicy.defaultRound)) }
                modeChip("\(FocusPolicy.longRound)m", active: session.mode == .countdown(minutes: FocusPolicy.longRound)) { session.reset(to: .countdown(minutes: FocusPolicy.longRound)) }
                if let est, FocusPolicy.customRound.contains(est) && est != FocusPolicy.defaultRound && est != FocusPolicy.longRound {
                    modeChip(PlanTimeModel.formatMinutes(est), active: session.mode == .countdown(minutes: est)) {
                        session.reset(to: .countdown(minutes: est))
                    }
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ControlLayout.radius)
                .strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false)
        }
    }

    private func modeChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .disabled(session.sleepSeconds > .zero)
            .buttonStyle(.plain)
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(active ? Ink.sheet : Ink.secondary)
            .background(active ? Ink.accent : Ink.sheet, in: Capsule())
    }

    private func documentSection(_ item: PlanItem) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            Text("关联文档").font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
            ForEach(item.documentKeys, id: \.self) { key in
                Button {
                    do {
                        if key == item.key { try model.revealPlan(item) }
                        else if let link = item.materials?.first(where: { $0.key == key }) {
                            try model.revealPlan(PlanItem(title: item.title, key: key, anchor: link.anchor))
                        }
                    }
                    catch { notice = error.localizedDescription }
                } label: {
                    HStack {
                        Image(systemName: "doc.text.fill").foregroundStyle(Ink.accent)
                        Text(documentTitle(for: key)).lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.right.square").font(.caption).foregroundStyle(Ink.secondary)
                    }
                    .padding(MistLayout.gap)
                    .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                }
                .buttonStyle(.plain)
            }
            if item.documentKeys.isEmpty {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    Text("尚未关联知识库文档").font(.caption).foregroundStyle(Ink.secondary)
                    HStack(spacing: MistLayout.gap) {
                        Button("新建笔记并关联") { createAndLinkNote(for: item) }
                            .controlSize(.small)
                            .disabled(item.origin == .omniFocus || model.writable.first(where: { $0.mode == .local }) == nil)
                        if let selected = model.selected, item.origin != .omniFocus {
                            Button("关联当前文档") { linkCurrentDocument(selected, to: item) }
                                .controlSize(.small)
                        }
                    }
                }
                .padding(MistLayout.gap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
    }

    private var subtasksSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            Text("子任务 (\(subtasks.count))").font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
            ForEach(subtasks) { child in
                HStack(spacing: MistLayout.gap) {
                    if child.origin != .omniFocus {
                        Button { toggleLocalStatus(child) } label: {
                            Image(systemName: child.status == .done ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(child.status == .done ? Ink.completion : Ink.secondary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Image(systemName: child.status == .done ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(Ink.secondary)
                    }
                    Text(verbatim: child.title)
                        .font(.callout)
                        .strikethrough(child.status == .done)
                        .lineLimit(2)
                }
            }
        }
    }

    private func noteSection(_ item: PlanItem) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            HStack {
                Text("进度备注").font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
                Spacer()
                if session.noteDraft != item.note {
                    Button("保存备注") { saveNote(for: item) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(Ink.accent)
                }
            }
            TextEditor(text: $session.noteDraft)
                .scrollContentBackground(.hidden)
                .font(.callout)
                .padding(6)
                .frame(height: 84)
                .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .overlay {
                    RoundedRectangle(cornerRadius: ControlLayout.radius)
                        .strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false)
                }
        }
    }

    private func documentTitle(for key: EntryKey) -> String {
        for shelf in model.shelves where shelf.id == key.library {
            if let doc = shelf.library.documents.first(where: { $0.id == key.document }) {
                return doc.title
            }
        }
        return item?.libraryName ?? "已关联文档"
    }

    private func toggleLocalStatus(_ target: PlanItem) {
        do {
            let next = try PlanWorkflow.updating(target, status: target.status == .done ? .todo : .done)
            try model.plans.save(next, replacing: target)
        } catch {
            notice = error.localizedDescription
        }
    }

    private func saveNote(for target: PlanItem) {
        do {
            try session.save(to: model.plans, recordTime: false)
            notice = "备注已保存。"
        } catch {
            notice = error.localizedDescription
        }
    }

    private func linkCurrentDocument(_ entry: Entry, to target: PlanItem) {
        do {
            var next = target
            next.key = entry.id
            next.libraryName = entry.library.name
            try model.plans.save(next, replacing: target)
            notice = "已关联「\(entry.doc.title)」。"
        } catch {
            notice = error.localizedDescription
        }
    }

    private func createAndLinkNote(for target: PlanItem) {
        guard let personal = model.writable.first(where: { $0.mode == .local }) else { return }
        let draft = Document(title: target.title, body: "# \(target.title)\n\n")
        model.openEditor(personal.library, draft, [])
        notice = "已在我的笔记打开草稿，保存后可在专注栏点击关联。"
    }

    private func requestExit() {
        session.pause()
        guard session.sleepSeconds == .zero else { session.collapsed = false; return }
        if session.pendingMinutes > .zero, item != nil {
            confirmExit = true
        } else {
            saveFocusTimeAndExit(recordTime: false)
        }
    }

    private func saveFocusTimeAndExit(recordTime: Bool) {
        do {
            try session.save(to: model.plans, recordTime: recordTime)
            model.endFocusSession(reopenPlanner: true)
        } catch {
            session.collapsed = false
            saveFailure = error.localizedDescription
            PlanArchivePolicy.log.error("Focus session save failed, retaining draft and timer")
        }
    }
}
