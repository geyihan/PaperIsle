import SwiftUI
import IsleCore
import OSLog

private enum BoardLayout {
    static let size = CGSize(width: 856, height: 502)
    static let inset: CGFloat = 16
    static let gap: CGFloat = 10
    static let small: CGFloat = 5
    static let radius: CGFloat = 7
    static let searchWidth: CGFloat = 238
    static let columnWidth: CGFloat = 198
    static let titleLines = 2
    static let quickLimit = 8
    static let quickTitle = 16
    static let pickerWidth: CGFloat = 320
    static let pickerHeight: CGFloat = 212
    static let editorWidth: CGFloat = 424
    static let headerHeight: CGFloat = 30
    static let dragThreshold: CGFloat = 5
    static let ghostOpacity = 0.55
    static let root = "根目录"
    static let empty = "拖到这里"
    static let hint = "拖动卡片或通过卡片菜单更改状态。点标题打开文档。"
    static let readOnly = "当前知识库只读。点标题打开文档。"
}

private enum BoardSpace: Hashable { case lanes }

private struct BoardFrames: PreferenceKey {
    static let defaultValue = [BoardStatus: CGRect]()
    static func reduce(value: inout [BoardStatus: CGRect], nextValue: () -> [BoardStatus: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct BoardDrag {
    let key: EntryKey
    let point: CGPoint
}

struct BoardSheet: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let folderID: UUID?

    @Environment(\.dismiss) private var dismiss
    @UIState private var query = ""
    @UIState private var report: BoardReport?
    @UIState private var scanError: String?
    @UIState private var writeError: String?
    @UIState private var editing: BoardEdit?
    @UIState private var saving = false
    @UIState private var destination: BoardStatus?
    @UIState private var jump = false
    @UIState private var frames = BoardFrames.defaultValue
    @GestureState private var drag: BoardDrag?

    private typealias Layout = BoardLayout
    private var active: Shelf? { model.shelves.first { $0.mount == shelf.mount } }
    private var input: BoardInput? { active.map { BoardInput(shelf: $0, folderID: folderID, query: query) } }
    private var busy: Bool { saving || model.inProgress }
    private var location: String {
        guard let folderID, let path = model.indexes[shelf.id]?.compactPath(to: folderID) else {
            return shelf.displayName
        }
        return shelf.displayName + " / " + path
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack(spacing: Layout.gap) {
                Text("文档看板").font(.title2.weight(.semibold)).fixedSize()
                Text(location).lineLimit(1).truncationMode(.middle).help(location)
                if !shelf.mode.writable { Text("只读").foregroundStyle(Ink.secondary).fixedSize() }
                Spacer()
                HStack {
                    TextField("搜索看板，支持 tag: 和全文", text: $query)
                        .textFieldStyle(.roundedBorder).frame(width: Layout.searchWidth)
                    if !query.isEmpty { IconButton("xmark.circle.fill", "清空搜索") { query = "" } }
                }.disabled(busy || active == nil)
            }.padding(Layout.inset)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let writeError {
                    Text(writeError).foregroundStyle(Ink.accent).textSelection(.enabled)
                } else if active != nil && scanError == nil {
                    Text(shelf.mode.writable ? Layout.hint : Layout.readOnly).foregroundStyle(Ink.secondary)
                }
                Spacer()
                if busy || (active != nil && scanError == nil && report?.input != input) {
                    ProgressView().controlSize(.small)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }.font(.callout).padding(Layout.inset)
        }
        .frame(width: Layout.size.width, height: Layout.size.height)
        .interactiveDismissDisabled(busy)
        .task(id: input) { await refresh(active, query: query) }
        .sheet(item: $editing) { request in
            BoardEditor(request: request) { status in
                editing = nil
                _ = submit([request.transfer], to: status)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if active == nil || scanError != nil {
            BlankState(symbol: "exclamationmark.triangle", title: "无法显示看板",
                       detail: scanError ?? BoardReport.stale.localizedDescription)
        } else if let report {
            if report.count == .zero {
                let empty = report.total == .zero
                BlankState(symbol: Workbench.boardSymbol, title: empty ? "暂无文档" : "没有匹配的文档",
                           detail: empty ? "这个范围的文档保存后会自动按状态分列。" : "修改或清空看板搜索条件。")
            } else {
                board(report).disabled(busy || report.input != input)
            }
        } else {
            ProgressView("正在整理状态…")
        }
    }

    private func board(_ result: BoardReport) -> some View {
        ScrollViewReader { reader in
            VStack(alignment: .leading, spacing: Layout.gap) {
                HStack(spacing: Layout.gap) {
                    Text("含子目录　\(result.count) / \(result.total) 篇文档").foregroundStyle(Ink.secondary)
                    Spacer()
                    Button("跳转到列 · \(result.columns.count)") { jump.toggle() }
                        .controlSize(.small)
                        .popover(isPresented: $jump) {
                            BoardJump(columns: result.columns) { status in
                                jump = false
                                reader.scrollTo(status, anchor: .leading)
                            }
                        }
                }.font(.callout)
                GeometryReader { area in
                    let drop = BoardDropArea(viewport: area.size, frames: frames)
                    let target = drag.flatMap { drop.destination(at: $0.point) }
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: Layout.gap) {
                            ForEach(result.columns) { column in
                                BoardLane(column: column, report: result, index: model.indexes[shelf.id],
                                          open: open, edit: { editing = $0 }, submit: submit,
                                          area: drop, motion: $drag, moving: drag?.key, targeted: column.id == target)
                                    .frame(height: area.size.height)
                                    .background {
                                        GeometryReader { proxy in
                                            Color.clear.preference(key: BoardFrames.self,
                                                value: [column.id: proxy.frame(in: .named(BoardSpace.lanes))])
                                        }
                                    }
                                    .id(column.id)
                            }
                        }
                    }
                    .coordinateSpace(name: BoardSpace.lanes)
                    .onPreferenceChange(BoardFrames.self) { frames = $0 }
                    .overlay(alignment: .topLeading) {
                        if let drag, let target {
                            Text(target.title).font(.callout).lineLimit(1)
                                .padding(Layout.small).background(.regularMaterial, in: RoundedRectangle(cornerRadius: Layout.radius))
                                .frame(maxWidth: Layout.columnWidth, alignment: .leading)
                                .offset(x: drag.point.x + Layout.gap, y: drag.point.y + Layout.gap)
                                .allowsHitTesting(false)
                        }
                    }
                    .clipped()
                }
            }
            .padding(.horizontal, Layout.inset).padding(.vertical, Layout.gap)
            .task(id: result.id) {
                guard result.input == input else { return }
                let target = destination ?? result.columns.first?.id
                destination = nil
                if let target { reader.scrollTo(target, anchor: .leading) }
            }
        }
    }

    private func refresh(_ shelf: Shelf?, query: String) async {
        scanError = nil
        guard let shelf else { report = nil; return }
        let previous = report, folderID = self.folderID
        let job = Task.detached(priority: .userInitiated) {
            if !query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            return try BoardReport(shelf: shelf, folderID: folderID, query: query, previous: previous)
        }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, next.input == input else { return }
            if next.count == .zero { destination = nil }
            report = next
            Desktop.log.debug("Board loaded \(next.count) documents in \(next.columns.count) columns")
        } catch {
            guard !Task.isCancelled else { return }
            report = nil
            scanError = error.localizedDescription
        }
    }

    private func open(_ entry: Entry) {
        guard !busy, let report, report.input == input, report.input.revision == entry.library.revision else { return }
        model.panel = nil
        model.navigate(entry.id)
    }

    private func submit(_ transfers: [BoardCardTransfer], to status: BoardStatus) -> Bool {
        do {
            guard !busy, let active, let report, report.input == input else { throw BoardReport.stale }
            let entry = try report.source(transfers, in: active)
            let document = try BoardStatus.updating(entry.doc, to: status.value)
            guard document.attributes != entry.doc.attributes else { return false }
            writeError = nil
            saving = true
            Task {
                defer { saving = false }
                do {
                    try await model.saveInline(document, replacing: entry)
                    destination = status
                } catch {
                    writeError = error.localizedDescription
                }
            }
            return true
        } catch {
            Desktop.log.error("Board change rejected before commit")
            writeError = error.localizedDescription
            return false
        }
    }
}

private struct BoardLane: View {
    let column: BoardColumn
    let report: BoardReport
    let index: LibraryIndex?
    let open: (Entry) -> Void
    let edit: (BoardEdit) -> Void
    let submit: ([BoardCardTransfer], BoardStatus) -> Bool
    let area: BoardDropArea
    let motion: GestureState<BoardDrag?>
    let moving: EntryKey?
    let targeted: Bool
    private typealias Layout = BoardLayout

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.small) {
            HStack {
                Text(column.id.title).font(.headline).lineLimit(1).help(column.id.title)
                Spacer()
                Text("\(column.entries.count)").font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
            }.frame(height: Layout.headerHeight)
            if column.entries.isEmpty {
                Text(Layout.empty).font(.callout).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: Layout.gap) {
                        ForEach(column.entries) { entry in
                            card(entry)
                        }
                    }
                }
            }
        }
        .padding(Layout.gap).frame(width: Layout.columnWidth).frame(maxHeight: .infinity, alignment: .top)
        .background(targeted ? Ink.selected : Ink.sidebar, in: RoundedRectangle(cornerRadius: Layout.radius))
        .contentShape(Rectangle())
    }

    private func card(_ entry: Entry) -> some View {
        HStack(alignment: .top, spacing: Layout.small) {
            if entry.mode.writable {
                let token = report.transfer(for: entry)
                label(entry)
                    .opacity(moving == entry.id ? Layout.ghostOpacity : 1)
                    .highPriorityGesture(move(token))
                Menu {
                    ForEach(report.choices.prefix(Layout.quickLimit)) { status in
                        if status == .unassigned {
                            Button("清除状态") { _ = submit([token], status) }.disabled(column.id == status)
                            Divider()
                        } else if status.title.count <= Layout.quickTitle {
                            Button("改为「\(status.value ?? status.title)」") { _ = submit([token], status) }
                                .disabled(column.id == status)
                        }
                    }
                    Divider()
                    Button("自定义状态…") {
                        edit(BoardEdit(entry: entry, transfer: token, choices: report.choices))
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("更改状态").accessibilityLabel("更改状态 · " + entry.doc.title)
            } else {
                label(entry)
            }
        }
        .padding(Layout.gap).background(Ink.sheet, in: RoundedRectangle(cornerRadius: Layout.radius))
    }

    private func move(_ token: BoardCardTransfer) -> some Gesture {
        DragGesture(minimumDistance: Layout.dragThreshold, coordinateSpace: .named(BoardSpace.lanes))
            .updating(motion) { value, state, _ in
                state = BoardDrag(key: token.key, point: value.location)
            }
            .onEnded { value in
                guard let status = area.destination(at: value.location), status != column.id else { return }
                _ = submit([token], status)
            }
    }

    private func label(_ entry: Entry) -> some View {
        let document = entry.doc
        let path = document.folderID.flatMap { index?.compactPath(to: $0) } ?? Layout.root
        return Button { open(entry) } label: {
            VStack(alignment: .leading, spacing: Layout.small) {
                Text(document.title).font(.body.weight(.medium)).foregroundStyle(Ink.primary)
                    .lineLimit(Layout.titleLines).multilineTextAlignment(.leading)
                if let project = document.attributes[DocumentField.project.rawValue] {
                    Text(project).font(.callout).foregroundStyle(Ink.accent).lineLimit(1)
                }
                Text(path).lineLimit(1).truncationMode(.head)
                HStack {
                    Text(document.modified, format: Desktop.dateFormat)
                    if !document.sources.isEmpty { Label("\(document.sources.count)", systemImage: "paperclip") }
                }
            }.font(.caption).foregroundStyle(Ink.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).help(document.title + "\n" + path)
    }
}

private struct BoardEdit: Identifiable {
    let entry: Entry
    let transfer: BoardCardTransfer
    let choices: [BoardStatus]
    var id: EntryKey { entry.id }
}

private struct BoardEditor: View {
    let request: BoardEdit
    let save: (BoardStatus) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var value = ""
    @FocusState private var focused: Bool
    private typealias Layout = BoardLayout

    private var issue: String? {
        do {
            let next = try BoardStatus.updating(request.entry.doc, to: value)
            return next.attributes == request.entry.doc.attributes ? "文档已经处于这个状态。" : nil
        } catch { return error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            Text("自定义状态").font(.headline)
            Text(request.entry.doc.title).foregroundStyle(Ink.secondary).lineLimit(Layout.titleLines)
            TextField("输入新状态或从下方选择", text: $value).focused($focused)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.small) {
                    ForEach(request.choices) { status in
                        if let name = status.value {
                            Button { value = name } label: {
                                HStack {
                                    Text(name).lineLimit(Layout.titleLines).multilineTextAlignment(.leading)
                                    if name == value { Image(systemName: "checkmark") }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(Layout.small).contentShape(Rectangle())
                                    .background(name == value ? Ink.selected : .clear,
                                                in: RoundedRectangle(cornerRadius: Layout.radius))
                            }.buttonStyle(.plain).help(name)
                        }
                    }
                }
            }.frame(height: Layout.pickerHeight)
            if let issue, !value.isEmpty { Text(issue).foregroundStyle(Ink.accent).font(.callout) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存状态") { save(BoardStatus(value: value)) }
                    .keyboardShortcut(.defaultAction).disabled(issue != nil)
            }
        }
        .padding(Layout.inset).frame(width: Layout.editorWidth)
        .paperPanelBackground()
        .onAppear { focused = true }
    }
}

private struct BoardJump: View {
    let columns: [BoardColumn]
    let select: (BoardStatus) -> Void
    @UIState private var search = ""
    private typealias Layout = BoardLayout

    var body: some View {
        VStack(spacing: Layout.gap) {
            TextField("查找状态列", text: $search)
            if search.utf8.count > ReadingPolicy.maxQueryBytes || search.count > Policy.maxQuery ||
                search.rangeOfCharacter(from: .controlCharacters) != nil {
                Text("搜索不能含控制字符或超过 \(Policy.maxQuery) 个字符。").foregroundStyle(Ink.accent)
                Spacer()
            } else {
                let term = search.clean
                let matches = term.isEmpty ? columns : columns.filter { $0.id.title.localizedCaseInsensitiveContains(term) }
                if matches.isEmpty {
                    Text("没有匹配的列").foregroundStyle(Ink.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Layout.gap) {
                            ForEach(matches) { column in
                                Button { select(column.id) } label: {
                                    HStack {
                                        Text(column.id.title).lineLimit(1)
                                        Spacer()
                                        Text("\(column.entries.count)").foregroundStyle(Ink.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).help(column.id.title)
                            }
                        }
                    }
                }
            }
        }
        .padding(Layout.inset).frame(width: Layout.pickerWidth, height: Layout.pickerHeight)
    }
}
