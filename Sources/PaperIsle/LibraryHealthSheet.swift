import SwiftUI
import OSLog
import IsleCore

private enum HealthLayout {
    static let width: CGFloat = 736
    static let height: CGFloat = 486
    static let sidebarWidth: CGFloat = 164
    static let categoryHeight: CGFloat = 31
    static let inset: CGFloat = 18
    static let gap: CGFloat = 12
    static let compact: CGFloat = 6
    static let ruleHeight: CGFloat = 36
    static let searchWidth: CGFloat = 148
    static let symbolWidth: CGFloat = 17
    static let title = "知识库健康检查"
    static let connect = "建立引用…"
    static let repair = "修复链接…"
    static let staleLink = "绑定已不在正文中，编辑并保存原文可清理旧绑定。"
    static let unavailable = "此知识库已断开，重新挂载后可检查。"
    static let log = Logger(subsystem: Policy.subsystem, category: "library-health")
}

extension LibraryHealthReport {
    func linkMode(for row: Row, group: LibraryHealthGroup) -> LinkRequest.Mode? {
        guard shelf.mode.writable, documents[row.id] != nil else { return nil }
        switch group {
        case .brokenLinks, .ambiguousLinks, .unboundLinks:
            return row.repairLabel.map { .repair(label: $0) }
        case .isolated:
            return .connect
        default:
            return nil
        }
    }
}

struct LibraryHealthSheet: View {
    private struct Filter: Equatable {
        let group: LibraryHealthGroup
        let query: String
        let scan: UUID
    }

    private struct Filtered {
        let input: Filter
        var rows: [LibraryHealthReport.Row] = []
        var error: String?
    }

    @ObservedObject var model: Workspace
    let shelf: Shelf
    @Environment(\.dismiss) private var dismiss
    @UIState private var scan = UUID()
    @UIState private var report: LibraryHealthReport?
    @UIState private var problem = ""
    @UIState private var group = LibraryHealthGroup.unfiled
    @UIState private var selected = Set<UUID>()
    @UIState private var query = ""
    @UIState private var filtered: Filtered?
    @UIState private var request: LinkRequest?
    @UIState private var hasLoaded = false

    private var filter: Filter { Filter(group: group, query: query, scan: scan) }

    private var mounted: Shelf? {
        model.shelves.first { $0.id == shelf.id && $0.library.root == shelf.library.root }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HealthLayout.gap) {
            HStack(spacing: HealthLayout.gap) {
                VStack(alignment: .leading, spacing: HealthLayout.compact) {
                    Text(HealthLayout.title).font(.title2.weight(.semibold))
                    if let live = mounted {
                        Text("\(live.displayName)　·　\(live.mode.label)　·　\(live.library.documents.count) 篇文档")
                            .lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: HealthLayout.compact)
                Button("重复资料…") { if let live = mounted { model.panel = .duplicates(live) } }
                    .disabled(mounted == nil || model.inProgress)
                Button("文件校验…") { if let live = mounted { model.panel = .audit(live) } }
                    .disabled(mounted == nil || model.inProgress)
            }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: HealthLayout.gap) {
                if let report, report.matches(mounted), problem.isEmpty {
                    let time = report.date.formatted(date: .omitted, time: .shortened)
                    Text("\(time) 检查完成　·　共 \(report.affectedCount) 篇文档待查看，已去重")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("重新检查") { scan = UUID() }
                    .disabled(mounted == nil || model.inProgress || (report == nil && problem.isEmpty))
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(HealthLayout.inset).frame(width: HealthLayout.width, height: HealthLayout.height)
        .task(id: scan) { await inspect() }
        .sheet(item: $request) { action in
            LinkRepairSheet(model: model, request: action) { scan = UUID() }
        }
    }

    @ViewBuilder private var content: some View {
        if mounted == nil {
            Text(HealthLayout.unavailable).foregroundStyle(.secondary)
        } else if !problem.isEmpty {
            Text(problem).foregroundStyle(Ink.accent).textSelection(.enabled)
        } else if let report {
            if report.matches(mounted) {
                HStack(alignment: .top, spacing: HealthLayout.gap) {
                    categories(report)
                    Divider()
                    results(report)
                }
                .disabled(model.inProgress)
            } else {
                Text("知识库内容或权限已变化，请重新检查。").foregroundStyle(.secondary)
            }
        } else {
            ProgressView("正在检查文档和目录…").controlSize(.small)
        }
    }

    private func categories(_ report: LibraryHealthReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(LibraryHealthGroup.allCases, id: \.self) { item in
                let active = group == item
                Button {
                    guard group != item else { return }
                    group = item
                    selected.removeAll()
                    query = ""
                } label: {
                    HStack {
                        Image(systemName: item.symbol).frame(width: HealthLayout.symbolWidth)
                        Text(item.title)
                        Spacer(minLength: 0)
                        Text("\(report.rows[item]?.count ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                    }
                    .foregroundStyle(active ? Ink.accent : Ink.primary)
                    .padding(.horizontal, HealthLayout.compact).frame(height: HealthLayout.categoryHeight)
                    .background(active ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: HealthLayout.compact))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
                .help(item.explanation)
            }
        }.frame(width: HealthLayout.sidebarWidth)
    }

    private func results(_ report: LibraryHealthReport) -> some View {
        let rows = report.rows[group] ?? []
        let input = filter
        let output = filtered?.input == input ? filtered : nil
        let visible = query.isEmpty ? rows : output?.rows ?? []
        let selectable = report.shelf.mode.writable && group != .emptyFolders
        return VStack(alignment: .leading, spacing: HealthLayout.compact) {
            HStack {
                Text("\(group.title)　\(visible.count) \(group.countUnit)").font(.headline)
                Spacer()
                TextField(group == .emptyFolders ? "查找文件夹名称" : "查找文档标题", text: $query)
                    .frame(width: HealthLayout.searchWidth)
                    .onChange(of: query) { _, _ in selected.removeAll() }
            }
            Text(group.explanation).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: HealthLayout.ruleHeight, alignment: .topLeading)
            Divider()
            if !query.isEmpty && output == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                let note = output?.error ?? (rows.isEmpty ? "暂无此类记录。" : "没有匹配的记录。")
                Text(note).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visible) { row in
                            line(row, in: report, selectable: selectable)
                            Divider()
                        }
                    }
                }.id(group)
                if selectable {
                    batchActions(visible, in: report)
                }
            }
        }.task(id: input) {
            filtered = nil
            guard !input.query.isEmpty else { return }
            do {
                try await Task.sleep(nanoseconds: Desktop.queryDelay)
                let work = Task.detached(priority: .userInitiated) {
                    try report.filteredRows(input.group, query: input.query)
                }
                let matches = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                    onCancel: { work.cancel() })
                guard input == filter, !Task.isCancelled else { return }
                filtered = Filtered(input: input, rows: matches)
            } catch {
                guard input == filter, !Task.isCancelled else { return }
                filtered = Filtered(input: input, error: error.localizedDescription)
            }
        }
    }

    private func line(_ row: LibraryHealthReport.Row, in report: LibraryHealthReport, selectable: Bool) -> some View {
        let path = model.indexes[shelf.id]?.compactPath(to: row.parent) ?? ""
        let folder = path.isEmpty ? "根目录" : path
        let detail = row.detail.isEmpty ? folder : row.detail + "　·　" + folder
        return HStack(spacing: HealthLayout.gap) {
            if selectable {
                Toggle("选择 " + row.title, isOn: Binding(get: { selected.contains(row.id) }, set: { value in
                    if value { selected.insert(row.id) } else { selected.remove(row.id) }
                })).labelsHidden().toggleStyle(.checkbox)
            }
            Button {
                perform([row.id], in: report) {
                    model.panel = nil
                    if group == .emptyFolders { model.openFolder(.folder(shelf.id, row.id)) }
                    else { model.navigate(EntryKey(library: shelf.id, document: row.id)) }
                }
            } label: {
                VStack(alignment: .leading, spacing: HealthLayout.compact) {
                    Text(row.title).lineLimit(1).truncationMode(.middle)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(row.title + ReadingPolicy.separator + detail)
            if group == .noText, let doc = report.documents[row.id], doc.sources.contains(where: \.supportsRecognition) {
                Button("识别文字…") { model.panel = .recognition(.document(EntryKey(library: shelf.id, document: doc.id))) }
                    .disabled(model.inProgress)
            }
            if group == .stale, let doc = report.documents[row.id] {
                Text(doc.modified.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let mode = report.linkMode(for: row, group: group), let doc = report.documents[row.id] {
                let title = group == .isolated ? HealthLayout.connect : HealthLayout.repair
                Button(title) {
                    perform([row.id], in: report, writing: true) {
                        let entry = Entry(library: report.shelf.library, mode: report.shelf.mode, doc: doc)
                        request = LinkRequest(entry: entry, mode: mode)
                    }
                }
                .fixedSize().controlSize(.small)
                .accessibilityLabel(title + row.title)
                .help(row.repairLabel.map { "为 [[\($0)]] 选择同库文档" } ?? "选择一篇同库文档引用本文")
            } else if group == .brokenLinks, selectable, row.repairLabel == nil {
                Image(systemName: group.symbol).foregroundStyle(Ink.secondary)
                    .accessibilityLabel(HealthLayout.staleLink).help(HealthLayout.staleLink)
            }
            Menu { actions(row, in: report) } label: {
                Image(systemName: "ellipsis.circle").frame(width: BrowserLayout.menuWidth)
            }.menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().help(row.title + "操作")
        }.padding(.vertical, HealthLayout.compact)
    }

    @ViewBuilder private func actions(_ row: LibraryHealthReport.Row, in report: LibraryHealthReport) -> some View {
        let library = report.shelf.library
        if group == .emptyFolders, let folder = report.folders[row.id] {
            Button("打开目录") {
                perform([row.id], in: report) {
                    model.panel = nil
                    model.openFolder(.folder(library.id, folder.id))
                }
            }
            if report.shelf.mode.writable {
                Button("重命名…") {
                    perform([row.id], in: report, writing: true) {
                        model.panel = .organize(library, .renameFolder(row.id))
                    }
                }
                Button("删除空文件夹…", role: .destructive) {
                    perform([row.id], in: report, writing: true) {
                        model.panel = .organize(library, .removeFolder(row.id))
                    }
                }
            }
        } else if let doc = report.documents[row.id] {
            let entry = Entry(library: library, mode: report.shelf.mode, doc: doc)
            Button("属性与双向链接…") {
                perform([row.id], in: report) { model.panel = .relations(entry) }
            }
            Button("打开所在目录") {
                perform([row.id], in: report) {
                    model.panel = nil
                    model.setScope(.place(library.id, row.parent))
                }
            }
            if report.shelf.mode.writable {
                Button("编辑文档…") { perform([row.id], in: report, writing: true) { model.edit(entry) } }
                Button("移动到文件夹…") {
                    perform([row.id], in: report, writing: true) {
                        model.panel = .organize(library, .moveDocuments([row.id]))
                    }
                }
                Button("添加标签…") {
                    perform([row.id], in: report, writing: true) {
                        model.panel = .organize(library, .addTags([row.id]))
                    }
                }
            }
        }
    }

    private func batchActions(_ visible: [LibraryHealthReport.Row], in report: LibraryHealthReport) -> some View {
        HStack {
            let all = !visible.isEmpty && selected.count == visible.count
            Button(all ? "取消全选" : "全选结果") { selected = all ? [] : Set(visible.map(\.id)) }
            if !selected.isEmpty {
                Text("已选 \(selected.count) 篇").foregroundStyle(.secondary)
                Spacer()
                Button("移动到…") {
                    perform(selected, in: report, writing: true) {
                        model.panel = .organize(report.shelf.library, .moveDocuments(selected))
                    }
                }
                Button("添加标签…") {
                    perform(selected, in: report, writing: true) {
                        model.panel = .organize(report.shelf.library, .addTags(selected))
                    }
                }
            }
        }.controlSize(.small)
    }

    private func perform(_ ids: Set<UUID>, in report: LibraryHealthReport, writing: Bool = false, action: () -> Void) {
        guard !model.inProgress else { return }
        do {
            if !query.isEmpty {
                guard let filtered, filtered.input == filter, ids.isSubset(of: filtered.rows.lazy.map(\.id))
                else { throw Problem("查找结果已变化，请重新选择。") }
            }
            try report.validate(ids, group: group, in: mounted, writing: writing)
            action()
        } catch {
            problem = error.localizedDescription
            HealthLayout.log.error("Rejected obsolete or invalid health selection")
        }
    }

    @MainActor private func inspect() async {
        guard let live = mounted else { problem = HealthLayout.unavailable; return }
        selected.removeAll()
        filtered = nil
        report = nil
        problem = ""
        let trace = scan.uuidString
        HealthLayout.log.info("Started library health check \(trace, privacy: .public)")
        let work = Task.detached(priority: .userInitiated) { try LibraryHealthReport(live) }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await work.value },
                                                              onCancel: { work.cancel() })
            try Task.checkCancellation()
            report = value
            // A repair may have cleared the category. Keep its empty state and
            // the user's title filter instead of jumping to an unrelated issue.
            if !hasLoaded {
                group = value.initialGroup
                hasLoaded = true
            }
            HealthLayout.log.info("Completed library health check \(trace, privacy: .public), documents flagged: \(value.affectedCount, privacy: .public)")
        } catch {
            guard !Task.isCancelled else { return }
            HealthLayout.log.error("Failed library health check \(trace, privacy: .public)")
            problem = error.localizedDescription
        }
    }
}
