import AppKit
import SwiftUI
import IsleCore
import OSLog

enum FocusJotUI {
    static let open = "专注随手记…", rescue = "查看原任务随手记…", heading = "专注随手记"
    static let symbol = "square.and.pencil", input = "本次新增文字"
    static let hint = "随手记单独保存在本机，不更改进度备注和计时。追加后仍保留草稿，直到手动舍弃。"
    static let missing = "原任务已移除或换期。可以复制这份随手记，不能追加到其他任务。"
    static let blocked = "随手记尚未保存。请打开随手记完成输入、重试或明确舍弃。"
    static let unsaved = "最新编辑仅在当前会话中。可先复制文字，再重试或放弃本次未保存的更改。"
    static let saved = "已保存到本机", saving = "正在保存到本机…", empty = "可输入新增文字"
    static let close = "关闭", retry = "重试保存", cancel = "取消"
    static let discard = "舍弃草稿", abandon = "放弃未保存的更改"
    static let confirm = "舍弃这份本机随手记？", confirmPending = "放弃尚未保存的编辑？"
    static let detail = "只清除当前任务本次执行的随手记。已追加的原文和日报草稿保持不变。"
    static let pendingDetail = "只放弃当前窗口未保存的文字，已保存的本机版本保持不变。"
    static let portion = "追加选中文字…", all = "追加全部文字…"
    static let titleLines = 2
    static func count(_ text: String) -> String { "\(text.count) / \(FocusJotPolicy.maxLength)" }
}

struct FocusJotButton: View {
    @ObservedObject var model: Workspace
    let target: FocusMaterialTarget

    var body: some View {
        if let session = model.focusSession, session.id == target.sessionID {
            FocusJotEntry(model: model, session: session, target: target).id(session.id)
        }
    }
}

struct FocusJotRescueButton: View {
    @ObservedObject var model: Workspace
    let session: FocusSessionState

    var body: some View {
        FocusJotEntry(model: model, session: session, target: nil).id(session.id)
    }
}

private struct FocusJotEntry: View {
    private typealias UI = FocusJotUI
    private struct Request: Identifiable {
        let id = UUID()
        let session: FocusSessionState
        let target: FocusMaterialTarget?
        let version: UUID
        let draft: FocusJotDraft
    }

    @ObservedObject var model: Workspace
    let session: FocusSessionState
    let target: FocusMaterialTarget?
    @UIState private var request: Request?
    @UIState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Button(action: open) {
                Label(target == nil ? UI.rescue : UI.open, systemImage: UI.symbol)
            }.controlSize(.small)
            if let issue { Text(verbatim: issue).font(.caption).foregroundStyle(.red) }
        }
        .sheet(item: $request) { request in
            FocusJotSheet(model: model, session: request.session, target: request.target,
                          version: request.version, draft: request.draft)
        }
    }

    private func open() {
        guard request == nil, session === model.focusSession else { return }
        if let target {
            guard target.sessionID == session.id, target.item.id == session.taskID,
                  target.item.reviewIdentity == session.reviewIdentity else { return }
        }
        do {
            let home = model.files.home
            let draft = try session.jot ?? FocusJotDraft(home: home, session: session)
            guard draft.belongs(to: session, home: home) else { throw FocusJotPolicy.stale }
            session.jot = draft
            issue = nil
            request = Request(session: session, target: target, version: target?.version ?? model.plans.generation,
                              draft: draft)
        } catch {
            issue = FocusJotPolicy.unavailable.message
            PlanArchivePolicy.log.warning("Focus jot unavailable, archive retained")
        }
    }
}

private struct FocusJotSheet: View {
    private typealias UI = FocusJotUI
    @ObservedObject var model: Workspace
    let session: FocusSessionState
    let target: FocusMaterialTarget?
    let version: UUID
    @ObservedObject var draft: FocusJotDraft
    @Environment(\.dismiss) private var dismiss
    @UIState private var removal: FocusJotDraft.Discard?

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text(UI.heading).font(.headline)
            if let target {
                Text(verbatim: target.item.title).font(.title3).lineLimit(UI.titleLines)
                Text(UI.hint).foregroundStyle(Ink.secondary)
            } else {
                Text(UI.missing).foregroundStyle(Ink.secondary)
            }
            HStack {
                Text(UI.input).font(.callout.weight(.semibold))
                Spacer()
                Text(UI.count(draft.text)).monospacedDigit()
            }
            FocusJotBuffer(draft: draft, readOnly: target == nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            if draft.needsRetry {
                HStack {
                    Text(UI.unsaved).foregroundStyle(.red)
                    Spacer()
                    Button(UI.retry) { perform { try draft.retry() } }
                }
            } else if draft.saving {
                Text(UI.saving).font(.caption).foregroundStyle(Ink.secondary)
            } else {
                Text(draft.hasDraft ? UI.saved : UI.empty).font(.caption).foregroundStyle(Ink.secondary)
            }
            if let issue = draft.issue { Text(verbatim: issue).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                Button(draft.needsRetry ? UI.abandon : UI.discard, role: .destructive) {
                    perform {
                        if draft.saving { try draft.prepareToLeave() }
                        removal = draft.discardRequest
                    }
                }.disabled(!draft.hasDraft)
                Spacer()
                Button(UI.close) { perform { try draft.prepareToLeave(); close() } }
                    .keyboardShortcut(.cancelAction).disabled(draft.needsRetry)
                if let target {
                    Button(UI.portion) { send(target, selectedOnly: true) }
                        .disabled(!canSend || draft.selection == nil)
                    Button(UI.all) { send(target, selectedOnly: false) }
                        .disabled(!canSend)
                }
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .interactiveDismissDisabled()
        .confirmationDialog(draft.needsRetry ? UI.confirmPending : UI.confirm, isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { request in
            Button(request.pending ? UI.abandon : UI.discard, role: .destructive) {
                perform {
                    try draft.discard(request, in: model, version: version, orphaned: target == nil)
                    close()
                }
            }
            Button(UI.cancel, role: .cancel) {}
        } message: { request in Text(request.pending ? UI.pendingDetail : UI.detail) }
        .sheet(item: Binding(get: { draft.preview }, set: { if $0 == nil { draft.endPreview() } })) { preview in
            if let target { FocusSendSheet(model: model, target: target, text: preview.text) }
        }
    }

    private var canSend: Bool {
        !model.inProgress && !draft.needsRetry && !draft.text.clean.isEmpty && draft.preview == nil
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { draft.explain(error) }
    }

    private func send(_ target: FocusMaterialTarget, selectedOnly: Bool) {
        perform {
            guard canSend, model.focusSession === session, session.jot === draft else { throw FocusJotPolicy.stale }
            try target.validate(model)
            try model.plans.checkRevision(target.version)
            _ = try draft.beginPreview(selectedOnly: selectedOnly)
        }
    }

    private func close() {
        if session.jot === draft { session.jot = nil }
        if session.message == UI.blocked { session.message = nil }
        dismiss()
    }
}

private struct FocusJotBuffer: NSViewRepresentable {
    let draft: FocusJotDraft
    let readOnly: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let view = FocusJotTextView(frame: .zero)
        view.isRichText = false
        view.importsGraphics = false
        view.isEditable = !readOnly
        view.isSelectable = true
        view.allowsUndo = !readOnly
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: MistLayout.gap, height: MistLayout.gap)
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textColor = .labelColor
        view.setAccessibilityLabel(FocusJotUI.input)
        draft.attach(view)
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        guard let view = scroll.documentView as? FocusJotTextView else { return }
        view.delegate = nil
        view.finishComposition = nil
    }
}
