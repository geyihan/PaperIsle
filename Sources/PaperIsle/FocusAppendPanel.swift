import SwiftUI
import IsleCore
import OSLog

struct FocusAppendPanel: View {
    private enum UI {
        static let destination = "目标文档", choose = "选择主来源或补充资料"
        static let empty = "没有可追加的文档。仅可选择本任务已关联、有文字正文、可写且没有待处理编辑的资料。"
        static let primary = "主来源"
        static func supplemental(_ index: Int) -> String { "补充资料 \(index + 1)" }
        static let confirm = "确认追加到文末", reload = "重新核对"
        static let stale = "无法核实任务、草稿或文档版本。请核对原文和权限后重新选择。"
        static let saved = "已将选中文字追加到关联文档末尾，原版本已保留。"
        static let rejected = "Linked document append or preview rejected"
        static let original = "原文末尾", checking = "正在核对关联文档…"
        static let contextLines = 2
        static func location(_ line: Int) -> String {
            "追加内容（含分隔换行） · 选中文字从第 \(line) 行开始"
        }
    }

    @ObservedObject var model: Workspace
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @ObservedObject private var transfer: TaskTransfer
    let target: FocusMaterialTarget
    let text: String
    @Binding var busy: Bool
    let finished: (String) -> Void
    @UIState private var selection: FocusAppendSelection?
    @UIState private var issue: String?
    @UIState private var reading: Task<Void, Never>?
    @UIState private var submission: Task<Void, Never>?

    init(model: Workspace, target: FocusMaterialTarget, text: String, busy: Binding<Bool>,
         finished: @escaping (String) -> Void) {
        self.model = model
        plans = model.plans
        links = model.taskLinks
        sync = model.omniRefresh
        writes = model.omniWrites
        transfer = model.taskTransfer
        self.target = target
        self.text = text
        _busy = busy
        self.finished = finished
    }

    var body: some View {
        let current = selection?.current(in: model) == true
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            if !busy, current, let selection, !selection.entries.isEmpty {
                Picker(UI.destination, selection: Binding(get: { selection.selected }, set: { key in
                    guard self.selection === selection else { return }
                    select(key)
                })) {
                    Text(UI.choose).tag(EntryKey?.none)
                    ForEach(selection.entries) { entry in
                        Text(verbatim: label(entry)).tag(Optional(entry.id))
                    }
                }
            }
            if busy || selection == nil || (reading != nil && current) {
                ProgressView(UI.checking).controlSize(.small)
            } else if !current || issue != nil {
                Text(verbatim: issue ?? UI.stale).foregroundStyle(.secondary)
                Button(UI.reload) { select(nil) }.disabled(busy || model.inProgress)
            } else if let selection, let preview = selection.preview,
                      let entry = selection.entries.first(where: { $0.id == preview.source.key }) {
                details(preview, entry: entry)
            }
        }
        .onAppear { select(nil) }
        .task(id: current ? selection?.id : nil) { [selection] in
            guard current, let active = selection else { return }
            do { try await active.monitor(in: model) }
            catch {
                guard !Task.isCancelled, self.selection === active else { return }
                reject(error)
            }
        }
        .onChange(of: current) { _, valid in
            if !valid { invalidate() }
        }
        .onDisappear {
            invalidate()
            submission?.cancel()
        }
    }

    private func label(_ entry: Entry) -> String {
        let role = target.item.materials?.firstIndex(where: { $0.key == entry.id }).map(UI.supplemental) ?? UI.primary
        return [role, entry.doc.title, entry.libraryName, entry.library.folderPath(entry.doc.folderID)]
            .joined(separator: PlanReport.Format.separator)
    }

    @ViewBuilder private func details(_ preview: FocusAppendPreview, entry: Entry) -> some View {
        MCPDestinationNotice(library: entry.library, folderID: entry.doc.folderID)
        Text(UI.original).font(.caption.weight(.semibold))
        Text(verbatim: String(preview.source.body.suffix(Desktop.summaryLength)))
            .lineLimit(UI.contextLines).truncationMode(.head).foregroundStyle(.secondary)
        Text(UI.location(preview.patch.line)).font(.caption.weight(.semibold))
        ScrollView {
            Text(verbatim: preview.patch.insertion)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(MistLayout.interval)
        }
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .id(entry.id)
        HStack {
            Spacer()
            Button(UI.confirm) { submit(preview) }
                .disabled(busy || model.inProgress || !preview.text.utf8.elementsEqual(text.utf8))
        }
    }

    private func select(_ key: EntryKey?) {
        guard !busy else { return }
        reading?.cancel()
        issue = nil
        if key == nil {
            selection?.invalidate()
            selection = FocusAppendSelection(model: model, target: target)
        }
        guard let active = selection else { return }
        reading = Task { @MainActor in
            defer { if !Task.isCancelled, selection === active { reading = nil } }
            do {
                try FocusSendGuard.validate(text)
                if let key {
                    try await active.select(key, text: text, in: model)
                } else {
                    try await active.load(in: model)
                    try Task.checkCancellation()
                    if active.entries.isEmpty { issue = UI.empty }
                }
            } catch {
                if !Task.isCancelled, selection === active { reject(error) }
            }
        }
    }

    private func submit(_ proposal: FocusAppendPreview) {
        guard !busy, submission == nil, reading == nil, let active = selection,
              active.preview === proposal, active.selected == proposal.source.key,
              proposal.text.utf8.elementsEqual(text.utf8) else { return }
        do { try active.checkPublication(in: model) } catch { reject(error); return }
        busy = true
        submission = Task { @MainActor in
            defer {
                submission = nil
                busy = false
            }
            do {
                try await proposal.save(in: model)
                active.invalidate()
                finished(UI.saved)
            } catch { reject(error) }
        }
    }

    private func invalidate() {
        reading?.cancel()
        reading = nil
        selection?.invalidate()
    }

    private func reject(_ error: Error) {
        invalidate()
        let message = (error as? Problem)?.message
        let safe = [FocusSendGuard.duplicate.message, MarkdownPolicy.limit.message, InlineEdit.busy.message,
                    FocusJotPolicy.stale.message, OmniWritePolicy.pending.message]
        issue = safe.first(where: { $0 == message }) ?? UI.stale
        PlanArchivePolicy.log.warning("\(UI.rejected, privacy: .public)")
    }
}
