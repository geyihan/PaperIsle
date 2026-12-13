import SwiftUI
import IsleCore
import OSLog

private enum ChecklistLayout {
    static let width: CGFloat = 774
    static let height: CGFloat = 518
    static let scope: CGFloat = 184
    static let search: CGFloat = 238
    static let status: CGFloat = 232
    static let progress: CGFloat = 94
    static let indent: CGFloat = 18
    static let gap: CGFloat = 10
    static let small: CGFloat = 4
    static let textLines = 2
    static let separator = " · "
    static let breadcrumb = " / "
    static let syntax = "在文档正文输入「- [ ] 任务」或「- [x] 任务」即可收录。"
    static let hint = "勾选会同步修改原文，点任务文字可定位原文。"
}

struct ChecklistCenter: View {
    private typealias Layout = ChecklistLayout
    @ObservedObject var model: Workspace
    private let startingAt: EntryKey?
    @Environment(\.dismiss) private var dismiss
    @UIState private var index = ChecklistIndex()
    @UIState private var filter: ChecklistFilter
    @UIState private var result: ChecklistPage?
    @UIState private var displayed: Request?
    @UIState private var scanError: String?
    @UIState private var issue: String?
    @UIState private var saving = false

    init(model: Workspace, startingAt: EntryKey? = nil) {
        self.model = model
        self.startingAt = startingAt
        _filter = UIState(initialValue: ChecklistFilter(scope: startingAt.map(ChecklistScope.document) ?? .all))
    }

    private struct Request: Equatable {
        struct Snapshot: Equatable {
            let mount: Mount
            let revision: UUID
        }
        let snapshots: [Snapshot]
        let filter: ChecklistFilter
    }

    private var request: Request {
        Request(snapshots: model.shelves.map { .init(mount: $0.mount, revision: $0.library.revision) }, filter: filter)
    }

    private var busy: Bool { saving || model.inProgress }

    private func selection<Value>(_ property: WritableKeyPath<ChecklistFilter, Value>) -> Binding<Value> {
        Binding(get: { filter[keyPath: property] }, set: { value in
            issue = nil
            filter[keyPath: property] = value
            filter.page = .zero
        })
    }

    var body: some View {
        let input = request
        let visible = displayed?.filter == input.filter ? result : nil
        let loading = displayed != input
        VStack(spacing: .zero) {
            controls(visible).padding(Layout.indent)
            Divider()
            Group {
                if let visible {
                    if visible.rows.isEmpty {
                        empty(visible)
                    } else {
                        rows(visible).disabled(loading)
                    }
                } else if let scanError, !loading {
                    BlankState(symbol: "exclamationmark.triangle", title: "清单暂不可用", detail: scanError)
                } else {
                    ProgressView().controlSize(.small)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.sheet)
            Divider()
            HStack(spacing: Layout.gap) {
                Text(issue ?? Layout.hint)
                    .font(.callout).foregroundStyle(issue == nil ? Ink.secondary : Ink.accent)
                    .lineLimit(Layout.textLines).help(issue ?? Layout.hint)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if let visible, visible.lastPage > .zero {
                    pagination(visible).disabled(loading)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(Layout.indent)
        }
        .frame(width: Layout.width, height: Layout.height).mistSheet()
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task(id: input) { await scan(input) }
    }

    private func controls(_ page: ChecklistPage?) -> some View {
        VStack(spacing: Layout.gap) {
            HStack(spacing: Layout.gap) {
                Text("任务清单").font(.title2.weight(.semibold))
                Picker("范围", selection: selection(\.scope)) {
                    Text("全部知识库").tag(ChecklistScope.all)
                    if let startingAt { Text("当前文档").tag(ChecklistScope.document(startingAt)) }
                    Divider()
                    ForEach(model.shelves) { shelf in
                        Text(shelf.displayName).tag(ChecklistScope.library(shelf.id))
                    }
                }.labelsHidden().frame(width: Layout.scope)
                Spacer()
                TextField("搜索任务、标题、标签或库名", text: selection(\.query))
                    .textFieldStyle(.roundedBorder).frame(width: Layout.search)
            }
            HStack(spacing: Layout.gap) {
                Picker("任务进度", selection: selection(\.status)) {
                    ForEach(ChecklistStatus.allCases, id: \.self) { status in
                        Text(status.rawValue).tag(status)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: Layout.status)
                Spacer()
                if let page, page.total > .zero {
                    Text("未完成 \(page.pending) · 已完成 \(page.completed) / \(page.total)")
                        .font(.callout).foregroundStyle(Ink.secondary).monospacedDigit()
                    ProgressView(value: Double(page.completed), total: Double(page.total))
                        .frame(width: Layout.progress).paperTint(Ink.completion)
                        .accessibilityLabel("完成进度")
                }
            }
        }
    }

    private func empty(_ page: ChecklistPage) -> some View {
        let none = page.total == .zero && filter.query.clean.isEmpty
        let done = page.total > .zero && filter.status == .pending
        return BlankState(symbol: done ? "checkmark.circle" : Workbench.checklistSymbol,
                          title: none ? "暂无任务" : (done ? "任务已全部完成" : "没有符合条件的任务"),
                          detail: none ? Layout.syntax : "切换任务进度、搜索词或范围可查看其他任务。")
    }

    private func rows(_ page: ChecklistPage) -> some View {
        ScrollView {
            LazyVStack(spacing: .zero) {
                ForEach(page.rows) { row in
                    HStack(spacing: Layout.gap) {
                        Button { toggle(row) } label: {
                            Image(systemName: row.item.checked ? "checkmark.square.fill" : "square")
                                .font(.title3).foregroundStyle(row.item.checked ? Ink.completion : Ink.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel((row.item.checked ? "标为未完成 " : "标为已完成 ") + row.item.text)
                        .help(row.entry.mode.writable ? "同步修改原文" : "只读知识库无法修改")
                        .disabled(!row.entry.mode.writable)
                        Button { open(row) } label: {
                            HStack(spacing: Layout.gap) {
                                VStack(alignment: .leading, spacing: Layout.small) {
                                    Text(row.item.text).lineLimit(Layout.textLines)
                                        .foregroundStyle(row.item.checked ? Ink.secondary : Ink.primary)
                                        .strikethrough(row.item.checked)
                                    Text(context(row)).font(.callout).lineLimit(1)
                                        .truncationMode(.middle).foregroundStyle(Ink.secondary)
                                }
                                Spacer()
                                if !row.entry.mode.writable {
                                    Text("只读").font(.caption).foregroundStyle(Ink.secondary)
                                }
                                Image(systemName: "arrow.up.right").foregroundStyle(Ink.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help("打开原文" + Layout.separator + row.item.text)
                        IconButton("calendar.badge.plus", PlanPolicy.planSelection) {
                            model.planChecklist(row)
                        }.disabled(busy || displayed != request)
                    }.padding(.vertical, Layout.gap)
                    Divider()
                }
            }.padding(.horizontal, Layout.indent)
        }.id(filter)
    }

    private func context(_ row: ChecklistRow) -> String {
        let folder = model.indexes[row.entry.id.library]?.compactPath(to: row.entry.doc.folderID)
        let path = [row.entry.libraryName, folder, row.entry.doc.title]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: Layout.breadcrumb)
        return [path, row.item.heading, "第 \(row.item.lineNumber) 行"]
            .compactMap { $0 }.joined(separator: Layout.separator)
    }

    private func pagination(_ page: ChecklistPage) -> some View {
        HStack(spacing: Layout.gap) {
            Button { filter.page -= 1 } label: { Image(systemName: "chevron.left") }
                .disabled(filter.page == .zero).accessibilityLabel("上一页")
            Text("\(filter.page + 1) / \(page.lastPage + 1)").monospacedDigit()
            Button { filter.page += 1 } label: { Image(systemName: "chevron.right") }
                .disabled(filter.page >= page.lastPage).accessibilityLabel("下一页")
        }
    }

    private func open(_ row: ChecklistRow) {
        guard !busy, displayed == request else { return }
        let input = request
        saving = true
        Task {
            defer { saving = false }
            let target = await Task.detached(priority: .userInitiated) { ClippingTarget(checklist: row) }.value
            guard input == request, !model.inProgress else {
                issue = ChecklistIndex.unavailable.message
                return
            }
            model.panel = nil
            model.navigate(row.entry.id)
            model.clippingTarget = target
            if target.range.length == .zero {
                Desktop.log.warning("Checklist line anchor unavailable")
                model.notify("已打开正文，无法准确定位第 \(row.item.lineNumber) 行。")
            }
        }
    }

    @MainActor private func scan(_ input: Request) async {
        do {
            if input.filter.query != displayed?.filter.query && !input.filter.query.isEmpty {
                try await Task.sleep(nanoseconds: Desktop.queryDelay)
            }
            let page = try await index.results(in: model.shelves, filter: input.filter)
            guard !Task.isCancelled, input == request else { return }
            if filter.page > page.lastPage {
                filter.page = page.lastPage
                return
            }
            result = page
            scanError = nil
            displayed = input
        } catch {
            guard !Task.isCancelled, input == request else { return }
            Desktop.log.error("Checklist scan rejected")
            scanError = error.localizedDescription
            result = nil
            displayed = input
        }
    }

    private func toggle(_ row: ChecklistRow) {
        guard !busy, displayed == request else { return }
        saving = true
        issue = nil
        Task {
            defer { saving = false }
            do {
                let shelf = model.shelves.first { $0.id == row.entry.id.library }
                let next = try row.toggled(in: shelf)
                try await model.saveInline(next, replacing: row.entry)
            } catch {
                Desktop.log.error("Checklist write rejected")
                issue = error.localizedDescription
            }
        }
    }
}
