import SwiftUI

/// A selection here only reveals details. It is independent of the checkboxes
/// in the creation view and never retains task identifiers for an action.
struct SOPDifferenceView: View {
    let difference: SOPDifference

    var body: some View { Comparison(rows: difference.rows) }

    enum UI {
        static let title = "SOP 原文与 OmniFocus 对照"
        static let line = "行号", status = "状态", source = "原文", external = "OmniFocus"
        static let empty = "没有可对照的步骤。"
        static let missing = "—", noLine = "无对应行", noTitle = "无可用标题"
        static let done = "已完成", open = "未完成", checked = "checkmark.circle.fill", pending = "circle"
        static let preview = "仅预览。不会认领、新建、改名、完成或删除任务。"
        static let instructions = "选择一行查看完整标题，用上下方向键切换。"
        static let lineWidth: CGFloat = 54, statusWidth: CGFloat = 108
        static let minimum: CGFloat = 76, preferred: CGFloat = 148
        static let detailHeight: CGFloat = 64
        static let singleLine = 1

        static func location(_ line: Int?) -> String { line.map { "第 \($0) 行" } ?? noLine }

        static func detail(_ status: SOPDifference.Status) -> String {
            switch status {
            case .unchanged: "原文与任务仍符合上次核实的记录。"
            case .added: "原文有新增步骤。创建前仍需单独选择和确认。"
            case .sourceChanged: "原文可能改名。右侧仅供核对，未认领候选任务。"
            case .externalChanged: "OmniFocus 中的任务已变更，保留两侧内容。"
            case .conflict: "两侧记录有冲突，无法安全合并。"
            case .completion: "完成状态有差异，保留原文勾选和任务状态。"
            case .missing: "原任务无法核实，请检查同步状态及项目范围。"
            case .removed: "原文已无对应步骤。仅预览移除，保留原任务。"
            case .ambiguous: "无法唯一确定对应关系，不认领或重复创建。"
            case .skipped: "该行已跳过，不纳入新建任务。"
            }
        }

        static func marker(_ status: SOPDifference.Status) -> (symbol: String, tint: Color) {
            switch status {
            case .unchanged: ("equal.circle", .secondary)
            case .added: ("plus.circle", .green)
            case .sourceChanged: ("pencil.circle", .orange)
            case .externalChanged: ("arrow.left.circle", .accentColor)
            case .conflict: ("exclamationmark.triangle", .red)
            case .completion: ("checkmark.circle", .accentColor)
            case .missing: ("questionmark.circle", .orange)
            case .removed: ("minus.circle", .orange)
            case .ambiguous: ("questionmark.diamond", .orange)
            case .skipped: ("arrow.turn.up.right", .secondary)
            }
        }

        static func caption(_ label: String, _ title: String?, done: Bool?) -> String {
            guard let title else { return "\(label) · \(noTitle)" }
            guard let done else { return "\(label) · \(title)" }
            return "\(label) · \(done ? Self.done : open) · \(title)"
        }

        static func selected(_ id: UUID?, in rows: [SOPDifference.Row]) -> SOPDifference.Row? {
            guard let id else { return nil }
            return rows.first { $0.id == id }
        }
    }

    struct Comparison: View {
        let rows: [SOPDifference.Row]
        @UIState private var selection: UUID?

        init(rows: [SOPDifference.Row], selection: UUID? = nil) {
            self.rows = rows
            _selection = UIState(initialValue: selection)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Text(UI.preview).font(.callout).foregroundStyle(.secondary)
                if rows.isEmpty {
                    Text(UI.empty).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Table(rows, selection: $selection) {
                        TableColumn(UI.line) { row in
                            Text(verbatim: row.line.map(String.init) ?? UI.missing)
                                .monospacedDigit().accessibilityLabel(UI.location(row.line))
                        }.width(UI.lineWidth)
                        TableColumn(UI.status) { row in
                            let marker = UI.marker(row.status)
                            HStack(spacing: MistLayout.gap) {
                                Image(systemName: marker.symbol).foregroundStyle(marker.tint)
                                Text(row.status.label).lineLimit(UI.singleLine)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(row.status.label)
                            .accessibilityHint(UI.detail(row.status))
                            .help(UI.detail(row.status))
                        }.width(UI.statusWidth)
                        TableColumn(UI.source) { row in
                            title(row.original, label: UI.source, done: row.sourceDone)
                        }.width(min: UI.minimum, ideal: UI.preferred)
                        TableColumn(UI.external) { row in
                            title(row.external, label: UI.external, done: row.externalDone)
                        }.width(min: UI.minimum, ideal: UI.preferred)
                    }
                    .accessibilityLabel(UI.title)
                    .accessibilityHint(UI.instructions)
                    detail.frame(height: UI.detailHeight, alignment: .topLeading)
                }
            }
        }

        private func title(_ text: String?, label: String, done: Bool?) -> some View {
            let caption = Text(verbatim: UI.caption(label, text, done: done))
            return HStack(spacing: MistLayout.gap) {
                if let done, text != nil {
                    Image(systemName: done ? UI.checked : UI.pending).foregroundStyle(.secondary)
                }
                Text(verbatim: text ?? UI.missing).lineLimit(UI.singleLine).truncationMode(.middle)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(caption)
            .help(caption)
        }

        @ViewBuilder private var detail: some View {
            if let row = UI.selected(selection, in: rows) {
                ScrollView {
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        Text(UI.detail(row.status)).fontWeight(.medium)
                        Text(verbatim: UI.caption(UI.source, row.original, done: row.sourceDone))
                        Text(verbatim: UI.caption(UI.external, row.external, done: row.externalDone))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.callout).textSelection(.enabled)
                }.id(row.id)
            } else {
                Text(UI.instructions).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
