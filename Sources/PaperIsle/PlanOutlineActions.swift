import SwiftUI
import IsleCore

/// Store a verified source row, not a selection or name that could subsequently
/// refer to another project. The creation sheet also carries the store version.
struct LocalInsertion: Sendable {
    let anchor: PlanItem
    let kind: PlanInsertion
}

struct PlanInsertionAction: Sendable {
    let external: Bool
    let submit: @MainActor @Sendable (PlanItem, PlanInsertion) -> Void

    func allows(_ item: PlanItem) -> Bool {
        switch item.origin {
        case .local: true
        case .omniFocus: external && !item.missing && item.status != .cancelled
        case .markdown: false
        }
    }
}

private struct PlanInsertKey: EnvironmentKey {
    static let defaultValue: PlanInsertionAction? = nil
}

extension EnvironmentValues {
    var planInsertion: PlanInsertionAction? {
        get { self[PlanInsertKey.self] }
        set { self[PlanInsertKey.self] = newValue }
    }
}

enum PlanOutlineUI {
    static let root = "顶级任务"
    static let parent = "上级任务"
    static let reparent = "选择上级"
    static let moveUp = "上移一级"
    static let clear = "移至顶层"
    static let locked = "父子任务共用项目。要更换项目，请先解除上下级关系。"
    static let ownDay = "预填同一天和标签，之后各自排期和完成。"
    static let search = "在同一项目内搜索上级任务"
    static let empty = "没有可选的上级。新建顶级任务后，可以直接为它添加子任务。"
    static let invalid = "请输入单行任务名或上级路径。"
    static let unavailable = "任务层级已变化，请重新打开。"
    static let remove = "移除当前任务及其改期记录和备注，直接子任务上移一级，保留下级内容和原文。"
    static let insert = "plus"
    static let rootSymbol = "list.bullet"
    static let childSymbol = "arrow.turn.down.right"
    static let menu = "保存并继续"
    static let sync = "写入后继续"
    static let lines = 1
    static let width: CGFloat = 354
    static let height: CGFloat = 242
}

/// The row action and the context menu always use the same source object.
struct PlanInsertionButtons: View {
    @Environment(\.planInsertion) private var action
    let item: PlanItem
    var allowChild = true

    var body: some View {
        if let action, action.allows(item) {
            if allowChild && LocalTaskTree.canAddChild(to: item) {
                Button(PlanInsertion.child.title) { action.submit(item, .child) }
            }
            Button(PlanInsertion.sibling.title) { action.submit(item, .sibling) }
        }
    }
}

struct PlanChildButton: View {
    @Environment(\.planInsertion) private var action
    let item: PlanItem

    var body: some View {
        if let action, action.allows(item), LocalTaskTree.canAddChild(to: item) {
            Button { action.submit(item, .child) } label: {
                Image(systemName: PlanOutlineUI.insert)
                    .font(.callout.weight(.medium)).foregroundStyle(Ink.accent)
                    .frame(width: PlanCalendarLayout.statusSize, height: PlanCalendarLayout.statusSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(PlanInsertion.child.title)
            .accessibilityLabel(PlanInsertion.child.title + PlanPolicy.separator + item.title)
        }
    }
}

struct LocalParentPicker: View {
    private typealias UI = PlanOutlineUI
    let tree: LocalTaskTree
    let item: PlanItem
    let choose: (UUID?) -> Void
    @UIState private var query = ""
    @FocusState private var searching: Bool

    private var candidates: [PlanItem]? {
        guard (try? PlanPolicy.checkInput(query, UI.parent, limit: PlanPolicy.maxTitle)) != nil else { return nil }
        let term = query.clean
        var rows = [PlanItem]()
        for candidate in tree.records.values {
            guard candidate.id != item.localParentID, tree.permits(candidate, for: item),
                  term.isEmpty || tree.path(to: candidate.id).localizedCaseInsensitiveContains(term) else { continue }
            rows.append(candidate)
        }
        return rows.sorted { a, b in
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            TextField(UI.search, text: $query).focused($searching).textFieldStyle(.roundedBorder)
            if item.localParentID != nil {
                Button(UI.clear) { choose(nil) }
            }
            Divider()
            let rows = candidates
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    if let rows, !rows.isEmpty {
                        ForEach(rows) { row in
                            Button { choose(row.id) } label: {
                                VStack(alignment: .leading, spacing: MistLayout.compact) {
                                    Text(verbatim: row.title).lineLimit(UI.lines)
                                    if let parent = row.localParentID {
                                        Text(verbatim: tree.path(to: parent)).lineLimit(UI.lines)
                                            .truncationMode(.middle).font(.caption).foregroundStyle(Ink.secondary)
                                    }
                                }.padding(.vertical, MistLayout.verticalInset)
                                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                            .help(tree.path(to: row.id)).buttonStyle(.plain)
                        }
                    } else { Text(rows == nil ? UI.invalid : UI.empty).foregroundStyle(Ink.secondary) }
                }
            }.frame(height: UI.height)
        }
        .frame(width: UI.width).padding(PlannerLayout.margin)
        .onAppear { searching = true }
    }
}
