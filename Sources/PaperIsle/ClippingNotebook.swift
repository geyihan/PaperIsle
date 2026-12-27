import SwiftUI
import OSLog
import IsleCore

private enum NotebookLayout {
    static let width: CGFloat = 764
    static let height: CGFloat = 494
    static let listWidth: CGFloat = 272
    static let editorWidth: CGFloat = 536
    static let editorHeight: CGFloat = 402
    static let lineLimit = 3
    static let previewLimit = 148
}

struct ClippingEditor: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ClippingStore
    let item: Clipping
    @UIState private var note: String
    private let existing: Bool
    private let context: ClippingLocation?
    @UIState private var problem = ""
    @UIState private var discard = false
    @FocusState private var writing: Bool

    init(item: Clipping, store: ClippingStore, existing: Bool = true, context: ClippingLocation? = nil) {
        self.context = context
        self.item = item
        self.store = store
        _note = UIState(initialValue: item.note)
        self.existing = existing
    }

    private var dirty: Bool { note != item.note }
    private var tooLong: Bool { note.count > ClippingPolicy.maxNote }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "编辑批注" : "新建摘录").font(.title2.weight(.semibold))
            Text(item.attribution).font(.callout).foregroundStyle(Ink.secondary)
                .lineLimit(2).help(item.attribution)
            ScrollView {
                Text(item.quote).font(.system(size: 15)).lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    .padding(.leading, 12).overlay(alignment: .leading) { Rectangle().fill(Ink.accent).frame(width: 2) }
            }.frame(maxHeight: 115)
            HStack {
                Text("批注").font(.headline)
                Spacer()
                Text("\(note.count) / \(ClippingPolicy.maxNote)").font(.caption.monospacedDigit())
                    .foregroundStyle(tooLong ? .red : Ink.secondary)
            }
            TextEditor(text: $note).focused($writing).font(.body).lineSpacing(4)
                .scrollContentBackground(.hidden).padding(6).background(Ink.sheet, in: RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if note.isEmpty { Text("写下想法，或直接保存引文").foregroundStyle(.secondary).padding(10).allowsHitTesting(false) }
                }
            if let issue = store.locations.issue { Text(issue).foregroundStyle(.red) }
            if let issue = store.issue { Text(issue).foregroundStyle(.red) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                Text("仅存本机，分享知识库时不包含摘录。").font(.callout).foregroundStyle(Ink.secondary)
                Spacer()
                Button("取消") { if dirty { discard = true } else { dismiss() } }.keyboardShortcut(.cancelAction)
                Button(existing ? "保存批注" : "保存摘录", action: save)
                    .keyboardShortcut("s").themedPrimary().disabled(tooLong || store.issue != nil)
            }
        }.padding(22).frame(width: NotebookLayout.editorWidth, height: NotebookLayout.editorHeight)
        .paperPanelBackground()
            .onAppear { writing = true; workspace.writingClipping = true }
            .onDisappear { workspace.writingClipping = false }
            .interactiveDismissDisabled(dirty)
            .confirmationDialog("放弃尚未保存的批注？", isPresented: $discard, titleVisibility: .visible) {
                Button("放弃修改", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
    }

    private func save() {
        do {
            if existing {
                try store.updateNote(note.clean, replacing: item)
            } else {
                var value = item
                value.note = note.clean
                try store.save(value)
                do {
                    guard let context, context.method == .captured else { throw LocationPolicy.invalid }
                    try store.relocate(value, to: context, expected: nil)
                } catch {
                    dismiss()
                    workspace.notify("摘录已保存，未保存定位上下文。可在我的摘录中重新核对。")
                    return
                }
            }
            dismiss()
            workspace.notify(existing ? "批注已更新" : "已加入我的摘录")
        } catch { problem = error.localizedDescription }
    }
}

struct ClippingNotebook: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ClippingStore
    let current: EntryKey?
    @UIState private var localOnly: Bool
    @UIState private var query = ""
    @UIState private var selected: UUID?
    @UIState private var editing: Clipping?
    @UIState private var locating: Clipping?
    @UIState private var original: Clipping?
    @UIState private var deleting: Clipping?
    @UIState private var exporting = false
    @UIState private var chosen = Set<UUID>()
    @UIState private var notes = false
    @UIState private var message = ""
    @UIState private var problem = ""
    @UIState private var busy = false

    init(store: ClippingStore, current: EntryKey?, filter: EntryKey?, focus: UUID? = nil) {
        self.store = store
        self.current = filter ?? current
        _selected = UIState(initialValue: focus)
        _localOnly = UIState(initialValue: filter != nil)
    }

    private var filtered: [Clipping] {
        let term = query.clean
        return store.items.filter { (!localOnly || $0.key == current) && $0.matches(term) }
    }

    var body: some View {
        let list = filtered
        let active = list.first { $0.id == selected } ?? list.first
        VStack(spacing: 0) {
            header(count: list.count, active: active)
            Divider()
            HStack(spacing: 0) {
                listing(list, active: active)
                Divider()
                if let item = active {
                    details(item)
                } else {
                    BlankState(symbol: "highlighter", title: query.isEmpty ? "还没有摘录" : "没有匹配的摘录",
                               detail: query.isEmpty ? "在正文或原文中选取文字，按 ⇧⌘H 摘录。" : "可以检索引文、批注、文档标题和出处。")
                        .frame(maxWidth: .infinity)
                }
            }
            Divider()
            footer(list)
        }
        .frame(width: NotebookLayout.width, height: NotebookLayout.height)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: selected) { _, _ in clearFeedback() }
        .onChange(of: active?.id) { _, next in
            if let original, original.id != next { self.original = nil }
        }
        .onChange(of: query) { _, value in
            if value.count > Policy.maxQuery { query = String(value.prefix(Policy.maxQuery)) }
            clearFeedback()
        }
        .onChange(of: localOnly) { _, _ in clearFeedback() }
        .sheet(item: $editing) { item in ClippingEditor(item: item, store: store).paperTint() }
        .sheet(item: $locating) { item in
            LocationSheet(item: item, target: store.target(item)).environmentObject(workspace).paperTint()
        }
        .sheet(item: $original) { item in PDFOriginalSheet(model: workspace, id: item.id).paperTint() }
        .confirmationDialog("从本机移除这条摘录及批注？", isPresented: Binding(get: { deleting != nil },
                            set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { item in
            Button("移除摘录", role: .destructive) {
                do { try store.remove(item.id, expected: item); clearFeedback() } catch { problem = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("仅移除本机摘录。原文仍然保留。") }
    }

    private func header(count: Int, active: Clipping?) -> some View {
        HStack(spacing: 12) {
            Text(exporting ? "整理摘录" : "我的摘录").font(.title3.weight(.semibold))
            Text("\(count) 则").foregroundStyle(Ink.secondary)
            Spacer()
            if exporting {
                Button(chosen.count == count ? "取消全选" : "全选当前结果") {
                    chosen = chosen.count == count ? [] : Set(filtered.map(\.id))
                    clearFeedback()
                }
                Toggle("包含个人批注", isOn: $notes).toggleStyle(.checkbox)
                    .onChange(of: notes) { _, _ in clearFeedback() }
            } else {
                Picker("范围", selection: $localOnly) {
                    Text("全部").tag(false)
                    Text("当前文档").tag(true)
                }.navigationSegments().fixedSize().disabled(current == nil)
                TextField("搜索引文、批注、出处", text: $query)
                    .textFieldStyle(.roundedBorder).frame(width: 185)
                Button("整理导出…") {
                    guard let active else { return }
                    chosen = [active.id]
                    notes = false
                    exporting = true
                    clearFeedback()
                }.disabled(active == nil)
            }
        }.padding(.horizontal, 18).frame(height: 58)
    }

    private func listing(_ list: [Clipping], active: Clipping?) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(list) { item in
                    HStack(spacing: 5) {
                        if exporting {
                            Toggle("选择摘录", isOn: Binding(get: { chosen.contains(item.id) }, set: { value in
                                if value { chosen.insert(item.id) } else { chosen.remove(item.id) }
                                clearFeedback()
                            })).toggleStyle(.checkbox).labelsHidden().accessibilityLabel("选择 " + item.documentTitle)
                        }
                        Button { selected = item.id } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(item.quote.prefix(NotebookLayout.previewLimit)))
                                    .lineLimit(NotebookLayout.lineLimit).lineSpacing(3).multilineTextAlignment(.leading)
                                HStack(spacing: 5) {
                                    if !item.note.isEmpty { Image(systemName: "text.bubble") }
                                    Text(item.documentTitle).lineLimit(1)
                                    Spacer(minLength: 0)
                                    Text(item.created.formatted(Desktop.dateFormat)).fixedSize()
                                }.font(.caption).foregroundStyle(Ink.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }.padding(10).background(item.id == active?.id ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: 7))
                }
            }.padding(8)
        }.frame(width: NotebookLayout.listWidth).frame(maxHeight: .infinity).background(Ink.chrome)
    }

    private func details(_ item: Clipping) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(item.attribution).font(.callout).foregroundStyle(Ink.secondary)
                    Text(item.quote).font(.system(size: 16)).lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 14)
                        .overlay(alignment: .leading) { Rectangle().fill(Ink.accent).frame(width: 2) }
                    if !exporting, let target = store.relocated[item.id] {
                        Divider()
                        Text("已确认的位置").font(.headline)
                        Text(verbatim: target.attribution)
                        if !target.quote.utf8.elementsEqual(item.quote.utf8) { Text(verbatim: target.quote) }
                        Button("撤销最近定位") {
                            do { try store.relocate(item, to: nil, expected: store.locations.binding(item)) }
                            catch { problem = LocationPolicy.stale.message }
                        }
                    }
                    if !item.note.isEmpty && (!exporting || notes) {
                        Divider()
                        Text("批注").font(.headline)
                        Text(item.note).lineSpacing(4)
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.id(item.id)
            if !exporting {
                HStack {
                    Button("核对位置…") { locating = item }.disabled(store.locations.issue != nil)
                    Button("回到原文") { reveal(item) }.themedPrimary()
                    if store.target(item).pdfAnchor != nil {
                        Button(PDFOriginalUI.open) { original = item }
                    }
                    Button(item.note.isEmpty ? "添加批注" : "编辑批注") { editing = item }
                    Spacer()
                    Button("移除…", role: .destructive) { deleting = item }
                }
            } else {
                Text(chosen.contains(item.id) ? "此条已选。仅输出勾选的内容和出处，不含原件。" : "此条未勾选，不会导出。")
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
        }.padding(20).background(Ink.sheet)
    }

    private func footer(_ list: [Clipping]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let issue = store.issue { Text(issue).foregroundStyle(.red) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            if !message.isEmpty { Text(message).foregroundStyle(Ink.accent) }
            HStack {
                if exporting {
                    Button("返回") { exporting = false; clearFeedback() }.keyboardShortcut(.cancelAction)
                    Text("已选 \(chosen.count) 则").foregroundStyle(Ink.secondary)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Group {
                        Button("复制 Markdown") { export(list, to: .clipboard) }
                        Button("另存为文件…") { export(list, to: .disk) }
                        Button("转为笔记…") { export(list, to: .draft) }.themedPrimary()
                    }.disabled(chosen.isEmpty)
                } else {
                    Text("仅存本机 · 共享知识库时不会包含摘录").foregroundStyle(Ink.secondary).font(.callout)
                    Spacer()
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func clearFeedback() { message = ""; problem = "" }

    private func reveal(_ item: Clipping) {
        clearFeedback()
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await ClippingDestination.reveal(item, in: workspace) }
            catch {
                ClippingOutput.log.warning("Clipping navigation stopped during source verification")
                problem = ClippingDestination.unavailable.message
            }
        }
    }

    private enum Output { case clipboard, draft, disk }
    private func export(_ list: [Clipping], to output: Output) {
        guard !busy else { return }
        let requested = list.filter { chosen.contains($0.id) }
        guard !requested.isEmpty, requested.count == chosen.count else { problem = "选择已变化，请重新勾选。"; return }
        let file = output == .disk ? ClippingOutput.destination() : nil
        if output == .disk && file == nil { return }
        let include = notes
        let excluded = workspace.shelves.map { $0.library.root } + [Desktop.home]
        clearFeedback()
        busy = true
        Task {
            defer { busy = false }
            do {
                let contents = try await Task.detached(priority: .userInitiated) {
                    let data = try ClippingMarkdown.render(requested, includeNotes: include)
                    if let file { try ClippingOutput.write(data, to: file, excluding: excluded) }
                    return data
                }.value
                switch output {
                case .clipboard: FilePanels.copy(contents); message = "已复制 \(requested.count) 则摘录"
                case .disk: message = "已保存 \(requested.count) 则摘录"
                case .draft:
                    guard let library = workspace.writable.first(where: { $0.mode == .local })?.library else {
                        throw Problem("个人知识库暂不可用。")
                    }
                    let draft = try ClippingOutput.draft(contents, items: requested)
                    workspace.openEditor(library, draft, [])
                }
            } catch { problem = error.localizedDescription }
        }
    }
}
