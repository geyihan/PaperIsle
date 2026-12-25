import SwiftUI
import IsleCore
import IsleStorage

/// A draft is tied to the exact shelf and grant shown when the editor opened.
/// Only explicit roots are persisted. A child included by its parent must stop
/// being readable if it is moved outside the selected branch.
struct MCPRangeDraft {
    enum Mode: String, CaseIterable {
        case off = "不允许访问", folders = "指定文件夹", all = "整库只读"
    }

    let shelf: Shelf
    let previous: MCPAccess.Grant?
    let index: LibraryIndex
    let invalid: Bool
    var mode: Mode
    var imagePreviews: Bool
    private(set) var roots = Set<UUID>()
    private(set) var included = Set<UUID>()
    private(set) var expanded: Set<Scope>
    private(set) var issue: String?

    init(shelf: Shelf, previous: MCPAccess.Grant?, index: LibraryIndex? = nil) {
        self.shelf = shelf
        self.previous = previous
        self.index = index ?? LibraryIndex(shelf.library)
        imagePreviews = previous?.imagePreviews ?? MCPAccess.defaultImagePreviews
        expanded = [.library(shelf.id)]
        guard let selected = previous?.folderIDs else {
            mode = previous == nil ? .off : .all
            invalid = false
            return
        }
        mode = .folders
        guard let visible = try? MCPAccess.visibleFolders(selected, in: shelf.library.folders) else {
            invalid = true
            return
        }
        invalid = false
        roots = selected
        included = visible
        // Stop at an already open ancestor to avoid walking a deep path for every sibling.
        for id in roots {
            var next = self.index.byID[id]?.parentID
            while let parent = next, expanded.insert(.folder(shelf.id, parent)).inserted {
                next = self.index.byID[parent]?.parentID
            }
        }
    }

    var rows: [FolderLine] { index.visible(in: shelf.id, expanded: expanded) }

    mutating func toggleExpansion(_ id: UUID) {
        let key = Scope.folder(shelf.id, id)
        if !expanded.insert(key).inserted { expanded.remove(key) }
    }

    mutating func select(_ id: UUID, enabled: Bool) {
        guard mode == .folders, index.byID[id] != nil else { return }
        var next = roots
        if enabled {
            guard !included.contains(id) else { return }
            // Choosing the parent replaces its selected descendants in one step.
            if !next.isEmpty { next.subtract(shelf.library.descendantIDs(of: id)) }
            next.insert(id)
        } else {
            guard next.remove(id) != nil else { return }
        }
        do {
            let visible = next.isEmpty ? [] : try MCPAccess.visibleFolders(next, in: shelf.library.folders)
            included = visible ?? []
            roots = next
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    var documentCount: Int {
        switch mode {
        case .off: return .zero
        case .all: return index.totals
        case .folders:
            return shelf.library.documents.count { $0.folderID.map(included.contains) == true }
        }
    }

    var request: MCPPermission? {
        let selection: Set<UUID>?
        switch mode {
        case .off:
            return previous == nil ? nil : .revoke(shelf.id)
        case .all:
            selection = nil
        case .folders:
            guard !roots.isEmpty else { return nil }
            selection = roots
        }
        if let previous, previous.folderIDs == selection, previous.imagePreviews == imagePreviews { return nil }
        return .allow(shelf, folderIDs: selection, imagePreviews: imagePreviews, replacing: previous)
    }
}

@MainActor
struct MCPRangeEditor: View {
    private enum Layout {
        static let gap: CGFloat = 12, inset: CGFloat = 10, small: CGFloat = 6
        static let title = "只读范围", cancel = "取消", save = "保存授权…", revoke = "撤回授权…"
        static let off = "关闭后，客户端不能再通过 MCP 读取这个知识库。已接收的内容无法收回。"
        static let all = "允许读取根目录和所有文件夹，包含今后新建、移入的文档。"
        static let folders = "包含子目录和今后新建、移入的文档。根目录中的文档不开放。"
        static let previews = "允许读取图片预览"
        static let previewNote = "所有已连接的客户端都可查看授权范围内的配图和图片附件预览，并可能将其发送给模型。关闭并保存后，后续请求只能读取文字。"
        static let limit = "最多选择 \(MCPAccess.maxFolderRoots) 个文件夹，篇数包含子目录。"
        static let missing = "原授权中的文件夹已失效，全库暂停读取。请重新选择范围或撤回授权。"
        static let empty = "还没有可选择的文件夹。"
        static let inherited = "随上级授权", explicit = "已单独授权"
        static let expand = "展开", collapse = "收起"
        static let openIcon = "chevron.down", closedIcon = "chevron.right"
    }

    @UIState private var draft: MCPRangeDraft
    let cancel: () -> Void
    let confirm: (MCPPermission) -> Void

    init(_ initial: MCPRangeDraft, cancel: @escaping () -> Void, confirm: @escaping (MCPPermission) -> Void) {
        _draft = UIState(initialValue: initial)
        self.cancel = cancel
        self.confirm = confirm
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            Text(draft.shelf.displayName).font(.title2.weight(.semibold)).lineLimit(1)
                .truncationMode(.middle).help(draft.shelf.library.root.path)
            Picker(Layout.title, selection: $draft.mode) {
                ForEach(MCPRangeDraft.Mode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }.pickerStyle(.segmented)
            if draft.invalid { Text(Layout.missing).foregroundStyle(.orange) }
            switch draft.mode {
            case .off: notice(Layout.off)
            case .all: notice(Layout.all)
            case .folders:
                Text(Layout.folders).foregroundStyle(.secondary)
                if draft.shelf.library.folders.isEmpty {
                    notice(Layout.empty)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: SidebarLayout.rowSpacing) {
                            ForEach(draft.rows) { line in folder(line) }
                        }.padding(Layout.inset)
                    }
                    .background(Ink.sheet, in: RoundedRectangle(cornerRadius: SidebarLayout.selectionRadius))
                    .overlay(RoundedRectangle(cornerRadius: SidebarLayout.selectionRadius).stroke(Ink.edge))
                    if let issue = draft.issue {
                        Text(issue).font(.callout).foregroundStyle(.red)
                    } else {
                        Text(Layout.limit).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if draft.mode != .off {
                VStack(alignment: .leading, spacing: Layout.small) {
                    Toggle(Layout.previews, isOn: $draft.imagePreviews)
                        .toggleStyle(.checkbox)
                        .accessibilityHint(Layout.previewNote)
                    Text(Layout.previewNote).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            HStack {
                if draft.mode == .folders {
                    Text("已选 \(draft.roots.count) 个文件夹 · 可读取 \(draft.documentCount) 篇文档")
                } else {
                    Text("可读取 \(draft.documentCount) 篇文档")
                }
                Spacer()
                Button(Layout.cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(draft.mode == .off ? Layout.revoke : Layout.save) {
                    if let request = draft.request { confirm(request) }
                }.keyboardShortcut(.defaultAction).themedPrimary().disabled(draft.request == nil)
            }
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func folder(_ line: FolderLine) -> some View {
        let id = line.id
        let open = draft.expanded.contains(.folder(draft.shelf.id, id))
        let inherited = draft.included.contains(id) && !draft.roots.contains(id)
        let covered = line.folder.parentID.map(draft.included.contains) == true
        return HStack(spacing: Layout.small) {
            if line.hasChildren {
                Button { draft.toggleExpansion(id) } label: {
                    Image(systemName: open ? Layout.openIcon : Layout.closedIcon)
                        .font(.caption).frame(width: SidebarLayout.disclosureWidth, height: SidebarLayout.rowHeight)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel((open ? Layout.collapse : Layout.expand) + line.folder.name)
            } else {
                Color.clear.frame(width: SidebarLayout.disclosureWidth)
            }
            let toggle = Toggle(line.folder.name, isOn: Binding(
                get: { draft.included.contains(id) },
                set: { draft.select(id, enabled: $0) }
            )).toggleStyle(.checkbox).lineLimit(1).help(draft.index.compactPath(to: id))
            if inherited {
                toggle.labelsHidden().disabled(true)
                Text(line.folder.name).lineLimit(1).help(draft.index.compactPath(to: id))
            } else {
                toggle
            }
            if covered {
                Text(inherited ? Layout.inherited : Layout.explicit).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(line.count) 篇").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(height: SidebarLayout.rowHeight)
        .padding(.leading, CGFloat(min(line.level, BrowserLayout.visibleLevels)) * BrowserLayout.indent)
    }
}
