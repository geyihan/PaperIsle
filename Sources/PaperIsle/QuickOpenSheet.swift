import SwiftUI
import OSLog
import IsleCore

private enum QuickOpenLayout {
    static let height: CGFloat = 442
    static let inset: CGFloat = 16
    static let gap: CGFloat = 8
    static let lineGap: CGFloat = 3
    static let radius: CGFloat = 6
    static let typeSize: CGFloat = 17
    static let searchHeight: CGFloat = 28
    static let badgeWidth: CGFloat = 120
    static let loadingOpacity = 0.5
    static let openEditorHint = "↑↓ 选择    ↩ 在标签中编辑可写笔记"
    static let openHint = "↑↓ 选择    ↩ 打开"
    static let placeholder = "标题、文件夹、知识库或 \(QuickOpenPolicy.tagPrefix)标签"
}

private struct QuickOpenRequest: Equatable {
    struct Source: Equatable {
        let mount: Mount
        let revision: UUID
    }
    let text: String
    let sources: [Source]
    let visits: [RecentVisit]
    let pins: [EntryKey]
    let folders: [Scope]

    @MainActor init(_ text: String, model: Workspace) {
        self.text = text
        sources = model.shelves.map { Source(mount: $0.mount, revision: $0.library.revision) }
        visits = model.recentVisits
        pins = model.pinnedDocuments
        folders = model.local.pinned ?? []
    }
}

struct QuickOpenCursor {
    private(set) var index = 0

    mutating func move(down: Bool, count: Int) {
        let step = down ? 1 : -1
        index = min(max(index + step, 0), max(0, count - 1))
    }

    mutating func constrain(to count: Int) {
        index = min(index, max(0, count - 1))
    }
}

struct QuickOpenSheet: View {
    @ObservedObject var model: Workspace
    @UIState private var query = ""
    @UIState private var loaded: QuickOpenRequest?
    @UIState private var pending: QuickOpenRequest?
    @UIState private var page: QuickOpenPage?
    @UIState private var issue: String?
    @UIState private var cursor = QuickOpenCursor()

    private var request: QuickOpenRequest { QuickOpenRequest(query, model: model) }

    var body: some View {
        let input = request
        let ready = input == loaded
        VStack(spacing: 0) {
            HStack(spacing: BrowserLayout.gap) {
                Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(Ink.secondary)
                QuickOpenField(text: query, onEdit: edit, onMove: move, onSubmit: submit, onCancel: close)
                    .frame(height: QuickOpenLayout.searchHeight)
                if !ready { ProgressView().controlSize(.small) }
                Button("取消", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(QuickOpenLayout.inset)
            Divider()
            Group {
                if let issue, ready {
                    BlankState(symbol: "exclamationmark.circle", title: "无法快速打开", detail: issue)
                } else if let page, !page.rows.isEmpty {
                    results(page.rows).disabled(!ready || model.inProgress).opacity(ready ? 1 : QuickOpenLayout.loadingOpacity)
                } else if ready {
                    BlankState(symbol: "magnifyingglass", title: "没有匹配的项目",
                               detail: "可按名称、路径或标签查找。正文和附件内容请用全库搜索。")
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Ink.sheet)
            Divider()
            HStack(spacing: BrowserLayout.gap) {
                Text(model.activeEditorID == nil ? QuickOpenLayout.openHint : QuickOpenLayout.openEditorHint)
                Spacer()
                if query.utf8.count <= ReadingPolicy.maxQueryBytes, query.clean.isEmpty, issue == nil {
                    Text("最近访问、置顶与最近更新")
                } else if let page, ready {
                    if page.total > page.rows.count {
                        Text("共 \(page.total) 项，显示前 \(page.rows.count) 项")
                    } else {
                        Text("\(page.total) 项")
                    }
                }
            }
            .font(.caption).foregroundStyle(Ink.secondary)
            .padding(.horizontal, QuickOpenLayout.inset).padding(.vertical, BrowserLayout.gap)
        }
        .frame(width: Desktop.sheetWidth, height: QuickOpenLayout.height)
        .mistSheet()
        .task(id: input) { await search(input) }
    }

    private func results(_ rows: [QuickOpenPage.Row]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { offset, row in
                        Button { open(row) } label: {
                            QuickOpenLine(row: row, selected: cursor.index == offset)
                        }
                        .buttonStyle(.plain).id(row.id)
                        .contextMenu {
                            if case .document = row.id {
                                Button(ReferencePolicy.open) { open(row, reference: true) }
                            }
                        }
                        .accessibilityAddTraits(cursor.index == offset ? .isSelected : [])
                    }
                }
                .padding(QuickOpenLayout.gap)
            }
            .onChange(of: cursor.index) { _, next in
                if rows.indices.contains(next) { proxy.scrollTo(rows[next].id) }
            }
            .onChange(of: loaded) { _, _ in
                if rows.indices.contains(cursor.index) { proxy.scrollTo(rows[cursor.index].id, anchor: .top) }
            }
        }
    }

    private func edit(_ text: String) {
        guard text != query else { return }
        pending = nil
        cursor = QuickOpenCursor()
        query = text
    }

    private func move(_ down: Bool) {
        pending = nil
        cursor.move(down: down, count: loaded == request ? (page?.rows.count ?? 0) : QuickOpenPolicy.rowLimit)
    }

    private func submit() {
        guard !model.inProgress else { return }
        let input = request
        guard input == loaded else { pending = input; return }
        guard let rows = page?.rows, rows.indices.contains(cursor.index) else { return }
        open(rows[cursor.index])
    }

    private func close() {
        pending = nil
        model.panel = nil
    }

    private func open(_ row: QuickOpenPage.Row, reference: Bool = false) {
        guard case .quickOpen = model.panel, !model.inProgress, loaded == request,
              let shelf = model.shelves.first(where: { $0.id == row.id.libraryID }) else { return }
        switch row.id {
        case let .document(key):
            guard shelf.id == key.library,
                  let document = shelf.library.documents.first(where: { $0.id == key.document })
            else { missing(); return }
            let editing = model.activeEditorID != nil && shelf.mode.writable
            close()
            let entry = Entry(library: shelf.library, mode: shelf.mode, doc: document)
            if reference {
                model.openReference(entry)
            } else if editing {
                model.edit(entry)
            } else {
                model.navigate(key)
            }
        case let .folder(library, folder):
            guard model.indexes[library]?.byID[folder] != nil else { missing(); return }
            close()
            model.openFolder(.folder(library, folder))
        case .library:
            close()
            model.setScope(.library(shelf.id), surface: .home)
        }
        Desktop.log.info("Opened a quick search result")
    }

    private func missing() {
        issue = "目标已变更，请刷新知识库后再试。"
        page = nil
        Desktop.log.error("Quick open target no longer available")
    }

    private func search(_ input: QuickOpenRequest) async {
        guard !Task.isCancelled, input == request else { return }
        do {
            if !input.text.isEmpty { try await Task.sleep(for: QuickOpenPolicy.delay) }
            try Task.checkCancellation()
            let shelves = model.shelves, local = model.local, indexes = model.indexes
            let job = Task.detached(priority: .userInitiated) {
                try QuickOpenSearch.run(input.text, shelves: shelves, state: local, indexes: indexes)
            }
            let output = try await withTaskCancellationHandler {
                try await job.value
            } onCancel: {
                job.cancel()
            }
            guard !Task.isCancelled, input == request else { return }
            page = output
            loaded = input
            issue = nil
            cursor.constrain(to: output.rows.count)
            Desktop.log.debug("Quick open matched \(output.total, privacy: .public) items")
            if input == pending { pending = nil; submit() }
        } catch {
            guard !Task.isCancelled, input == request else { return }
            loaded = input
            issue = error.localizedDescription
            page = nil
            pending = nil
            Desktop.log.info("Rejected invalid quick open input")
        }
    }
}

private struct QuickOpenLine: View {
    let row: QuickOpenPage.Row
    let selected: Bool
    @UIState private var hovered = false

    private var symbol: String {
        switch row.id {
        case .document: return "doc.text"
        case .folder: return "folder"
        case .library: return "books.vertical"
        }
    }

    var body: some View {
        HStack(spacing: BrowserLayout.gap) {
            Image(systemName: symbol).frame(width: BrowserLayout.iconWidth)
                .foregroundStyle(selected ? Ink.accent : Ink.secondary)
            VStack(alignment: .leading, spacing: QuickOpenLayout.lineGap) {
                HStack(spacing: QuickOpenLayout.gap) {
                    Text(row.name).font(.body.weight(.medium)).foregroundStyle(Ink.primary)
                    if row.pinned {
                        Image(systemName: "pin.fill").accessibilityLabel("置顶")
                    } else if row.recent {
                        Image(systemName: "clock").accessibilityLabel("最近访问")
                    }
                }
                .lineLimit(1).truncationMode(.middle)
                HStack {
                    Text(row.location).lineLimit(1).truncationMode(.middle)
                    if let id = row.disambiguation { Text(id).monospaced().fixedSize() }
                }
            }
            Spacer(minLength: 0)
            if let tag = row.tag {
                Text(String(QuickOpenPolicy.tagPrefix) + tag)
                    .lineLimit(1).frame(maxWidth: QuickOpenLayout.badgeWidth, alignment: .trailing)
            }
            if selected { Image(systemName: "return").foregroundStyle(Ink.accent).accessibilityHidden(true) }
        }
        .font(.caption).foregroundStyle(Ink.secondary)
        .padding(.horizontal, BrowserLayout.gap).frame(height: BrowserLayout.rowHeight)
        .background(selected ? Ink.selected : hovered ? Ink.chrome : .clear,
                    in: RoundedRectangle(cornerRadius: QuickOpenLayout.radius))
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .help(row.location + QuickOpenPolicy.breadcrumb + row.name)
    }
}

/// Let the field editor handle composition, accents and shortcuts. Bare navigation
/// commands belong to this sheet only when no input method is composing text.
private struct QuickOpenField: NSViewRepresentable {
    let text: String
    let onEdit: (String) -> Void
    let onMove: (Bool) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FirstResponderField()
        field.delegate = context.coordinator
        field.stringValue = text
        field.placeholderString = QuickOpenLayout.placeholder
        field.setAccessibilityLabel("快速打开")
        field.font = .systemFont(ofSize: QuickOpenLayout.typeSize)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ view: NSTextField, context: Context) {
        context.coordinator.field = self
    }

    final class FirstResponderField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: QuickOpenField
        init(_ field: QuickOpenField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) {
            guard let input = notification.object as? NSTextField else { return }
            field.onEdit(input.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)): field.onMove(true)
            case #selector(NSResponder.moveUp(_:)): field.onMove(false)
            case #selector(NSResponder.insertNewline(_:)): field.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): field.onCancel()
            default: return false
            }
            return true
        }
    }
}
