import SwiftUI
import IsleCore

private enum SubscriptionLayout {
    static let width: CGFloat = 748
    static let height: CGFloat = 480
    static let sidebar: CGFloat = 202
    static let inset: CGFloat = 18
    static let gap: CGFloat = 10
    static let detailGap: CGFloat = 4
    static let rowInset: CGFloat = 5
    static let pathFont = Font.caption
}

/// Preserve the per-library entry point, opening the same inbox on that subscription.
struct SubscriptionSheet: View {
    let shelf: Shelf
    @EnvironmentObject private var model: Workspace

    var body: some View { SubscriptionCenter(model: model, startingAt: shelf.id) }
}

struct SubscriptionCenter: View {
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var selection: UUID?

    private typealias Layout = SubscriptionLayout
    private var mounts: [Mount] { model.local.mounts.filter { $0.mode == .readOnly } }

    init(model: Workspace, startingAt id: UUID? = nil) {
        self.model = model
        let sources = model.local.mounts.filter { $0.mode == .readOnly }
        let unread = sources.first { (model.subscriptionCounts[$0.id] ?? 0) > 0 }
        let available = sources.first { mount in model.shelves.contains { $0.mount == mount } }
        _selection = UIState(initialValue: id ?? unread?.id ?? available?.id ?? sources.first?.id)
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack {
                Text("订阅更新").font(.title2.weight(.semibold))
                if !mounts.isEmpty {
                    let total = mounts.reduce(0) { $0 + (model.subscriptionCounts[$1.id] ?? 0) }
                    Text("\(mounts.count) 个只读库 · \(total) 条未读").foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.refresh() } label: { Label("刷新知识库", systemImage: "arrow.clockwise") }
                    .disabled(model.inProgress)
            }.padding(Layout.inset)
            Divider()
            HStack(spacing: .zero) {
                if !mounts.isEmpty {
                    List(mounts, selection: $selection) { mount in
                        sidebarRow(mount)
                    }.listStyle(.sidebar).frame(width: Layout.sidebar).disabled(model.inProgress)
                    Divider()
                }
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Button("只读挂载…") { model.mountExisting() }.disabled(model.inProgress)
                Spacer()
                Text("打开文档保留未读状态，已读记录仅存本机。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(Layout.inset)
        }
        .frame(width: Layout.width, height: Layout.height)
        .alert("订阅更新", isPresented: Binding(get: { !model.inProgress && model.errorMessage != nil },
                                           set: { if !$0 { model.errorMessage = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(model.errorMessage ?? "") }
    }

    private func sidebarRow(_ mount: Mount) -> some View {
        let connected = model.shelves.contains { $0.mount == mount }
        let count = model.subscriptionCounts[mount.id] ?? 0
        return HStack {
            Text(mount.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: .zero)
            if !connected {
                Text("未连接").font(.caption).fixedSize()
            } else if count > 0 {
                Text("\(count)").font(.callout.monospacedDigit()).fixedSize()
                    .accessibilityLabel("\(count) 条未读")
            }
        }.padding(.vertical, Layout.rowInset).help(mount.path).tag(mount.id)
    }

    @ViewBuilder private var detail: some View {
        if model.inProgress {
            ProgressView("正在读取知识库…").controlSize(.small)
        } else if mounts.isEmpty {
            BlankState(symbol: "folder.badge.plus", title: "还没有订阅",
                       detail: "只读挂载同事分享的知识库文件夹。首次挂载记录当前版本，之后启动或刷新时检查更新。")
        } else if let mount = mounts.first(where: { $0.id == selection }) {
            if let shelf = model.shelves.first(where: { $0.mount == mount }),
               let baseline = model.local.baselines?.first(where: { $0.libraryID == mount.id }) {
                SubscriptionDetail(model: model, shelf: shelf, baseline: baseline).id(mount)
            } else {
                VStack(spacing: Layout.gap) {
                    Text(mount.path).lineLimit(1).truncationMode(.middle).help(mount.path)
                    BlankState(symbol: "folder.badge.questionmark", title: "暂时无法检查更新",
                               detail: "检查共享文件夹是否可用，再刷新知识库。缺少连接时不会将文档计为已移除。")
                }.padding(Layout.inset)
            }
        } else {
            BlankState(symbol: "books.vertical", title: "选择一个只读库", detail: "从左侧选择需要查看的知识库。")
        }
    }
}

struct SubscriptionSnapshot: Sendable {
    typealias Change = LibraryBaseline.Change
    struct Key: Hashable, Sendable {
        let mount: Mount
        let revision: UUID
        let session: UUID

        init(shelf: Shelf, baseline: LibraryBaseline) {
            mount = shelf.mount
            revision = shelf.library.revision
            session = baseline.sessionID
        }

        @MainActor func isCurrent(in model: Workspace) -> Bool {
            !model.inProgress && mount.mode == .readOnly && model.local.mounts.contains(mount)
                && model.local.baselines?.contains { $0.libraryID == mount.id && $0.sessionID == session } == true
                && model.shelves.contains { $0.mount == mount && $0.library.revision == revision }
        }
    }

    let key: Key
    let changes: [Change]
    let folders: [UUID: UUID]
    private let groups: [Change.Kind: [Change]]

    private init(key: Key, changes: [Change], folders: [UUID: UUID]) {
        self.key = key
        self.changes = changes
        self.folders = folders
        groups = Dictionary(grouping: changes, by: \.kind)
    }

    // Run the full content comparison off the main actor, once per loaded baseline.
    static func compare(_ shelf: Shelf, with baseline: LibraryBaseline) async -> Self? {
        guard !Task.isCancelled, shelf.mode == .readOnly, shelf.id == baseline.libraryID else { return nil }
        let rows = baseline.changes(in: shelf.library)
        guard !Task.isCancelled else { return nil }
        var folders = [UUID: UUID]()
        for doc in shelf.library.documents { folders[doc.id] = doc.folderID }
        Desktop.log.info("Subscription comparison completed, changes=\(rows.count, privacy: .public)")
        return Self(key: Key(shelf: shelf, baseline: baseline), changes: rows, folders: folders)
    }

    func rows(_ kind: Change.Kind?) -> [Change] {
        guard let kind else { return changes }
        return groups[kind] ?? []
    }

    /// Only used after a synchronous, successful acknowledgement of this exact snapshot.
    func subtracting(_ ids: Set<UUID>, newKey: Key) -> Self {
        Self(key: newKey, changes: changes.filter { !ids.contains($0.id) }, folders: folders)
    }
}

private struct SubscriptionDetail: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let baseline: LibraryBaseline
    @Environment(\.dismiss) private var dismiss
    @UIState private var snapshot: SubscriptionSnapshot?
    @UIState private var kind: Change.Kind?

    private typealias Layout = SubscriptionLayout
    private typealias Change = LibraryBaseline.Change
    private var key: SubscriptionSnapshot.Key { .init(shelf: shelf, baseline: baseline) }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            VStack(alignment: .leading, spacing: Layout.detailGap) {
                Text(shelf.library.name).font(.headline).lineLimit(1).help(shelf.library.name)
                Text(shelf.library.root.path).font(Layout.pathFont).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(shelf.library.root.path)
            }.padding(.horizontal, Layout.inset)
            if let snapshot, snapshot.key == key {
                if snapshot.changes.isEmpty {
                    blank("暂无未读更新", detail: "启动纸屿或刷新时检查变化。")
                } else {
                    updates(snapshot)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.vertical, Layout.inset)
        .task(id: key) {
            guard snapshot?.key != key,
                  let report = await SubscriptionSnapshot.compare(shelf, with: baseline),
                  !Task.isCancelled, report.key.isCurrent(in: model) else { return }
            snapshot = report
        }
    }

    private func blank(_ title: String, detail: String) -> some View {
        BlankState(symbol: "checkmark.circle", title: title, detail: detail)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func updates(_ report: SubscriptionSnapshot) -> some View {
        let visible = report.rows(kind)
        Picker("更新类型", selection: $kind) {
            Text("全部 \(report.changes.count)").tag(Optional<Change.Kind>.none)
            ForEach(Change.Kind.allCases, id: \.self) { category in
                Text("\(category.rawValue) \(report.rows(category).count)").tag(Optional(category))
            }
        }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, Layout.inset)
        if visible.isEmpty {
            blank("此类更新已读完", detail: "切换到“全部”查看其余未读更新。")
        } else {
            List(visible) { change in
                HStack(spacing: Layout.gap) {
                    Text(change.kind.rawValue).font(.caption).foregroundStyle(.secondary).fixedSize()
                    if change.kind == .removed {
                        Text(change.title).foregroundStyle(.secondary).lineLimit(1).help(change.title)
                        Spacer()
                    } else {
                        document(change, report: report)
                    }
                    Button("标为已读") { acknowledge([change.id], report: report) }
                        .buttonStyle(.borderless).controlSize(.small)
                        .accessibilityLabel("将「\(change.title)」标为已读")
                }.padding(.vertical, Layout.rowInset)
            }.listStyle(.inset)
            HStack {
                Spacer()
                Button(kind == nil ? "本库全部标为已读" : "标记此类已读（\(visible.count)）") {
                    acknowledge(Set(visible.map(\.id)), report: report)
                }
            }.padding(.horizontal, Layout.inset)
        }
    }

    private func document(_ change: Change, report: SubscriptionSnapshot) -> some View {
        let folder = report.folders[change.id]
        let path = folder == nil ? "根目录" : (model.indexes[shelf.id]?.compactPath(to: folder) ?? "")
        let detail = change.previous.map { "原名「\($0)」 · \(path)" } ?? path
        return Button {
            guard report.key.isCurrent(in: model) else { return }
            dismiss()
            model.navigate(.init(library: shelf.id, document: change.id))
        } label: {
            VStack(alignment: .leading, spacing: Layout.detailGap) {
                Text(change.title).lineLimit(1)
                Text(detail).font(Layout.pathFont).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).help(change.title + "\n" + detail)
    }

    private func acknowledge(_ ids: Set<UUID>, report: SubscriptionSnapshot) {
        guard report.key.isCurrent(in: model), !ids.isEmpty,
              model.markRead(shelf, ids: ids.count == report.changes.count ? nil : ids),
              let next = model.local.baselines?.first(where: { $0.libraryID == shelf.id }) else { return }
        snapshot = report.subtracting(ids, newKey: .init(shelf: shelf, baseline: next))
    }
}
