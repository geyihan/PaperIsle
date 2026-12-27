import SwiftUI
import AppKit
import IsleCore
import OSLog

struct FocusJotRecoverySheet: View {
    private enum UI {
        static let title = "找回专注随手记"
        static let detail = "可找回已完成、已取消、已移除或已换期任务的本机草稿。当前专注中的草稿请在专注栏查看。复制或舍弃不会改动任务、工时或新一期草稿。"
        static let empty = "没有需要找回的随手记。", noText = "空白草稿"
        static let choose = "选择一份草稿查看原文。", refresh = "重新检查"
        static let copy = "复制全文", copied = "已复制全文", discarded = "已舍弃所选草稿。"
        static let discard = "舍弃这份旧稿？"
        static let discardDetail = "仅舍弃当前选中的本机草稿，不能撤销。其他任务和已追加的文字保持不变。"
        static let snippetLines = 2, identifierLength = 8
        static func skipped(_ count: Int) -> String { "有 \(count) 份草稿无法核实，未显示，原文件保留。" }
        static func identity(_ row: FocusJotRecovery.Row) -> String {
            let task = row.store.taskID.uuidString.prefix(identifierLength)
            let occurrence = row.store.reviewIdentity.uuidString.prefix(identifierLength)
            return "任务 \(task) · 本次 \(occurrence)"
        }
    }

    private struct Selection {
        let row: FocusJotRecovery.Row
        let text: String
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var plans: PlanStore
    @Environment(\.dismiss) private var dismiss
    @UIState private var request = UUID()
    @UIState private var recovery: FocusJotRecovery?
    @UIState private var selected: Selection?
    @UIState private var removal: FocusJotRecovery.Row?
    @UIState private var issue: String?
    @UIState private var notice: String?

    init(model: Workspace) {
        self.model = model
        plans = model.plans
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text(UI.title).font(.headline)
            Text(UI.detail).foregroundStyle(Ink.secondary)
            if let recovery, recovery.version == plans.generation, plans.issue == nil {
                if recovery.unreadable > .zero {
                    Text(UI.skipped(recovery.unreadable)).foregroundStyle(Ink.secondary)
                }
                if recovery.rows.isEmpty {
                    Text(UI.empty)
                } else {
                    content(recovery)
                }
            } else if issue == nil {
                ProgressView().controlSize(.small)
            }
            Spacer(minLength: .zero)
            if let issue { Text(verbatim: issue).foregroundStyle(.red) }
            if let notice { Text(verbatim: notice).foregroundStyle(Ink.secondary) }
            Divider()
            HStack {
                Button(UI.refresh) { refresh() }
                Spacer()
                Button(FocusJotUI.close) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .task(id: request) { await load(request) }
        .onChange(of: plans.generation) { _, _ in refresh() }
        .onChange(of: plans.issue) { _, _ in refresh() }
        .onChange(of: model.focusSession?.id) { _, _ in refresh() }
        .confirmationDialog(UI.discard, isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { row in
            Button(FocusJotUI.discard, role: .destructive) {
                perform {
                    guard let recovery, row == selected?.row else { throw FocusJotPolicy.stale }
                    try recovery.discard(row, in: model)
                    refresh()
                    notice = UI.discarded
                }
            }
            Button(FocusJotUI.cancel, role: .cancel) {}
        } message: { row in
            Text(UI.identity(row) + PlanReport.Format.newline + UI.discardDetail)
        }
    }

    private func content(_ page: FocusJotRecovery) -> some View {
        HStack(alignment: .top, spacing: PlannerLayout.gap) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    ForEach(page.rows) { row in
                        Button {
                            perform { selected = Selection(row: row, text: try page.read(row, in: model)) }
                        } label: {
                            VStack(alignment: .leading, spacing: MistLayout.compact) {
                                Text(verbatim: row.sample.isEmpty ? UI.noText : row.sample)
                                    .lineLimit(UI.snippetLines)
                                Text(UI.identity(row)).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(MistLayout.gap)
                            .background(row.id == selected?.row.id ? Ink.selected : Ink.paper,
                                        in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(width: Desktop.listWidth)
            Divider()
            if let selected {
                VStack(alignment: .leading, spacing: MistLayout.gap) {
                    Text(UI.identity(selected.row)).font(.caption).foregroundStyle(Ink.secondary)
                    ScrollView {
                        Text(verbatim: selected.text.isEmpty ? UI.noText : selected.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(MistLayout.gap)
                    }
                    .id(selected.row.id)
                    .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    HStack {
                        Button(FocusJotUI.discard, role: .destructive) { removal = selected.row }
                        Spacer()
                        Button(UI.copy) {
                            perform {
                                try page.copy(selected.row, in: model) { value in
                                    let board = NSPasteboard.general
                                    board.clearContents()
                                    return board.setString(value, forType: .string)
                                }
                                notice = UI.copied
                            }
                        }.disabled(selected.text.isEmpty)
                    }
                }
            } else {
                Text(UI.choose).foregroundStyle(Ink.secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func refresh() {
        recovery = nil
        selected = nil
        removal = nil
        issue = nil
        notice = nil
        request = UUID()
    }

    private func load(_ id: UUID) async {
        do {
            let page = try await FocusJotRecovery.list(in: model)
            guard id == request, !Task.isCancelled else { return }
            recovery = page
        } catch {
            guard id == request, !Task.isCancelled else { return }
            explain(error)
        }
    }

    private func perform(_ action: () throws -> Void) {
        issue = nil
        notice = nil
        do { try action() }
        catch { explain(error) }
    }

    private func explain(_ error: Error) {
        selected = nil
        issue = (error as? Problem)?.message ?? FocusJotPolicy.unavailable.message
        PlanArchivePolicy.log.warning("Recovery operation rejected for local focus jot")
    }
}
