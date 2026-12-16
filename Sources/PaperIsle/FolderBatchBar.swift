import SwiftUI

enum FolderBatchUI {
    static let start = "选择"
    static let startHint = "选择本层和展开区的文章"
    static let startIcon = "checklist"
    static let finish = "完成"
    static let selectAll = "全选"
    static let clear = "取消全选"
    static let allHint = "仅选择本层和当前展开区的文章，不含快捷方式"
    static let check = "checkmark.square.fill"
    static let partial = "minus.square.fill"
    static let blank = "square"
    static let tag = "标签"
    static let addTags = "添加标签…"
    static let removeTags = "移除标签…"
    static let move = "移动到…"
    static let share = "分享选集…"
    static let selectHint = "点按勾选或取消，按住 ⇧ 连选"
    static let stale = "文章或所在位置已改变，请重新选择。"

    static func quantity(_ count: Int) -> String { "\(count) 篇文章" }
    static func selected(_ count: Int) -> String { "已选 \(count) 篇" }
}

struct FolderBatchBar: View {
    private typealias UI = FolderBatchUI
    private typealias Layout = FolderPageLayout
    let selection: FolderBatchSelection
    let total: Int
    let ready: Bool
    let selectAll: () -> Void
    let perform: (FolderBatchSelection.Action) -> Void
    let finish: () -> Void

    var body: some View {
        let count = selection.ids.count
        let all = count > .zero && total == count
        HStack(spacing: Layout.gap) {
            Button(action: selectAll) {
                Label(all ? UI.clear : UI.selectAll,
                      systemImage: all ? UI.check : (count == .zero ? UI.blank : UI.partial))
            }
            .help(UI.allHint).disabled(!ready || total == .zero)
            Text(UI.selected(count)).monospacedDigit().foregroundStyle(Ink.secondary)
            Spacer(minLength: .zero)
            HStack(spacing: Layout.gap) {
                if selection.page.mode.writable {
                    Button(UI.move) { perform(.move) }
                    Menu(UI.tag) {
                        Button(UI.addTags) { perform(.addTags) }
                        Button(UI.removeTags) { perform(.removeTags) }
                    }.menuStyle(.borderlessButton).fixedSize()
                }
                Button(UI.share) { perform(.share) }
            }
            .disabled(!ready || count == .zero)
            Divider().frame(height: Layout.name)
            Button(UI.finish, action: finish).keyboardShortcut(.cancelAction)
        }
        .font(.callout.weight(.medium)).foregroundStyle(Ink.accent)
        .frame(height: Layout.actionSize)
    }
}
