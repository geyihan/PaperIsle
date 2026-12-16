import SwiftUI
import IsleCore

struct MarkdownCell: Equatable, Hashable, Sendable {
    var row: Int
    var column: Int
    static let first = Self(row: .zero, column: .zero)
}

struct MarkdownTableRequest: Identifiable {
    let id = UUID()
    let revision: UUID
    let source: String
    let selection: NSRange
    let table: MarkdownTable?
    let cell: MarkdownCell

    func needsDiscardConfirmation(_ draft: MarkdownTableDraft, hasInvalidInput: Bool) -> Bool {
        hasInvalidInput || draft != MarkdownTableDraft(table: table)
    }
}

enum TableEditorPolicy {
    static let symbol = "tablecells"
    static let title = "插入或编辑表格"
    static let insert = "插入表格", update = "编辑表格"
    static let paste = "粘贴表格"
    static let discardTitle = "放弃表格修改？"
    static let discardMessage = "本次表格修改尚未写入正文，放弃后无法恢复。"
    static let discard = "放弃修改", resume = "继续编辑"
    static let stale = Problem("正文或选区已变化，无法写入表格。请关闭表格并重新打开。")
    static let selection = Problem("请将光标放在插入位置，或点击已有表格中的单元格。")
    static let clipboard = Problem("剪贴板中没有可用的制表符文本。")
    static let invalid = "每格最多 \(MarkdownTablePolicy.maxCell) 字，不能包含换行、制表符或控制字符。"
    static let pasteSymbol = "doc.on.clipboard"
    static let messageLines = 2
    static let pasteHint = "从当前格开始覆盖，制表符分列，换行分行。超出原表会自动扩展。"
    static let limitHint = "最多 \(MarkdownTablePolicy.maxColumns) 列、\(MarkdownTablePolicy.maxRows) 行（含表头）。保存时去掉单元格两端的普通空格。"
    static let width: CGFloat = 698, height: CGFloat = 406, inset: CGFloat = 18, gap: CGFloat = 12
    static let cellWidth: CGFloat = 138, cellHeight: CGFloat = 36, gutter: CGFloat = 42
    static let columnCount = 4, cellPadding: CGFloat = 9, rule: CGFloat = 1
    static let rowSymbol = "rectangle.split.1x2", columnSymbol = "rectangle.split.2x1"
    static let next = 1
}

extension MarkdownTable.Alignment {
    var caption: String {
        switch self {
        case .natural: "默认"
        case .left: "左对齐"
        case .center: "居中"
        case .right: "右对齐"
        }
    }

    var alignment: TextAlignment {
        switch self {
        case .natural, .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }
}

/// All edits stay local until Apply. The parent rechecks the original body and
/// uses a single undoable Markdown replacement, even for a multi-cell paste.
struct MarkdownTableEditor: View {
    private typealias Layout = TableEditorPolicy
    private enum Removal: String, Identifiable {
        case row = "删除当前行", column = "删除当前列"
        var id: Self { self }
    }
    let request: MarkdownTableRequest
    let save: (MarkdownTableDraft) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: MarkdownTableDraft
    @UIState private var selected: MarkdownCell
    @UIState private var issue: String?
    @UIState private var removal: Removal?
    @UIState private var confirmingDiscard = false
    // Keep incomplete input visible for correction without admitting it into
    // the draft. Row and column indices stay fixed until correction or cancel.
    @UIState private var invalidInput = [MarkdownCell: String]()
    @FocusState private var editing: MarkdownCell?

    init(request: MarkdownTableRequest, save: @escaping (MarkdownTableDraft) throws -> Void) {
        self.request = request
        self.save = save
        let initial = MarkdownTableDraft(table: request.table)
        _draft = UIState(initialValue: initial)
        let valid = initial.rows.indices.contains(request.cell.row) && initial.alignments.indices.contains(request.cell.column)
        _selected = UIState(initialValue: valid ? request.cell : .first)
    }

    private var title: String { request.table == nil ? Layout.insert : Layout.update }
    private var editableRow: Bool { selected.row > .zero }
    private var canAddRow: Bool { draft.rows.count < MarkdownTablePolicy.maxRows }
    private var canAddColumn: Bool { draft.alignments.count < MarkdownTablePolicy.maxColumns }
    private var alignment: Binding<MarkdownTable.Alignment> {
        Binding(get: { valid(selected) ? draft.alignments[selected.column] : .natural }, set: {
            guard valid(selected) else { return }
            draft.alignments[selected.column] = $0
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(title).font(.title2.weight(.semibold))
                Text("\(draft.rows.count - Layout.next) 行数据 · \(draft.alignments.count) 列")
                    .font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                Spacer()
                Button { paste() } label: { Label(Layout.paste, systemImage: Layout.pasteSymbol) }
                    .help(Layout.pasteHint).disabled(!invalidInput.isEmpty)
            }
            tools.disabled(!invalidInput.isEmpty)
            grid
            if let invalid = invalidInput.keys.min(by: { ($0.row, $0.column) < ($1.row, $1.column) }) {
                Text("第 \(invalid.row + Layout.next) 行，第 \(invalid.column + Layout.next) 列。\(Layout.invalid)")
                    .font(.callout).foregroundStyle(.red)
            } else if let issue {
                Text(issue).font(.callout).foregroundStyle(.red).lineLimit(Layout.messageLines).help(issue)
            } else {
                Text(Layout.limitHint).font(.caption).foregroundStyle(Ink.secondary)
            }
            HStack {
                Text("Tab 切换单元格，回车向下移动").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消") {
                    if request.needsDiscardConfirmation(draft, hasInvalidInput: !invalidInput.isEmpty) {
                        confirmingDiscard = true
                    } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                .confirmationDialog(Layout.discardTitle, isPresented: $confirmingDiscard, titleVisibility: .visible) {
                    Button(Layout.discard, role: .destructive) { dismiss() }
                    Button(Layout.resume, role: .cancel) {}
                } message: {
                    Text(Layout.discardMessage)
                }
                Button(request.table == nil ? "插入" : "应用") { apply() }
                    .themedPrimary().keyboardShortcut(.return, modifiers: .command).disabled(!invalidInput.isEmpty)
            }
        }
        .padding(Layout.inset).frame(width: Layout.width, height: Layout.height)
        .interactiveDismissDisabled()
        .confirmationDialog(removal?.rawValue ?? "", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { action in
            Button(action.rawValue, role: .destructive) { remove(action) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("删除的内容将在应用表格后从正文移除。取消表格编辑可保留原文。")
        }
    }

    private var tools: some View {
        HStack(spacing: Layout.gap) {
            Button { addRow() } label: { Label("添加行", systemImage: Layout.rowSymbol) }
                .help("在当前行下方添加一行").disabled(!canAddRow)
            Button { addColumn() } label: { Label("添加列", systemImage: Layout.columnSymbol) }
                .help("在当前列右侧添加一列").disabled(!canAddColumn)
            Menu {
                Button(Removal.row.rawValue) { removal = .row }.disabled(!editableRow)
                Button(Removal.column.rawValue) { removal = .column }
                    .disabled(draft.alignments.count <= Layout.next)
            } label: { Text("删除") }.fixedSize()
            Spacer()
            Picker("第 \(selected.column + Layout.next) 列", selection: alignment) {
                ForEach(MarkdownTable.Alignment.allCases, id: \.self) { Text($0.caption).tag($0) }
            }.pickerStyle(.segmented).fixedSize()
        }.controlSize(.small)
    }

    private var grid: some View {
        let shown = min(draft.alignments.count, Layout.columnCount)
        let width = max(Layout.cellWidth, (Layout.width - Layout.inset * 2 - Layout.gutter) / CGFloat(shown))
        return ScrollViewReader { reader in
            ScrollView([.horizontal, .vertical]) {
                VStack(spacing: .zero) {
                    ForEach(draft.rows.indices, id: \.self) { row in
                        HStack(spacing: .zero) {
                            Text(row == .zero ? "表头" : String(row))
                                .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                                .frame(width: Layout.gutter, height: Layout.cellHeight)
                                .background(Ink.wash)
                            ForEach(draft.alignments.indices, id: \.self) { column in
                                field(MarkdownCell(row: row, column: column), width: width)
                            }
                        }
                        Divider()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: DocumentMetrics.radius))
            .overlay {
                RoundedRectangle(cornerRadius: DocumentMetrics.radius)
                    .strokeBorder(Ink.edge, lineWidth: Layout.rule).allowsHitTesting(false)
            }
            .onAppear {
                editing = selected
                reader.scrollTo(selected)
            }
            .onChange(of: editing) { _, cell in
                guard let cell, valid(cell) else { return }
                selected = cell
                reader.scrollTo(cell)
            }
        }
    }

    private func valid(_ cell: MarkdownCell) -> Bool {
        draft.rows.indices.contains(cell.row) && draft.alignments.indices.contains(cell.column)
    }

    private func field(_ cell: MarkdownCell, width: CGFloat) -> some View {
        let value = Binding<String>(get: {
            guard valid(cell) else { return "" }
            return invalidInput[cell] ?? draft.rows[cell.row][cell.column]
        }, set: { text in
            guard valid(cell) else { return }
            guard MarkdownTablePolicy.accepts(text) else {
                invalidInput[cell] = text.utf8.count <= Policy.maxRecord ? text : draft.rows[cell.row][cell.column]
                return
            }
            invalidInput[cell] = nil
            draft.rows[cell.row][cell.column] = text
            issue = nil
        })
        return TextField("", text: value)
            .accessibilityLabel("第 \(cell.row + Layout.next) 行，第 \(cell.column + Layout.next) 列")
            .textFieldStyle(.plain).font(cell.row == .zero ? .headline : .body)
            .multilineTextAlignment(draft.alignments[cell.column].alignment)
            .padding(.horizontal, Layout.cellPadding)
            .frame(width: width, height: Layout.cellHeight)
            .background(cell.row == .zero ? Ink.selected : .clear)
            .overlay(alignment: .leading) { Divider() }
            .overlay {
                if selected == cell || invalidInput[cell] != nil {
                    Rectangle().strokeBorder(invalidInput[cell] == nil ? Ink.accent : .red, lineWidth: Layout.rule * 2).allowsHitTesting(false)
                }
            }
            .focused($editing, equals: cell)
            .id(cell)
            .onSubmit {
                if cell.row < draft.rows.count - Layout.next {
                    move(to: MarkdownCell(row: cell.row + Layout.next, column: cell.column))
                } else if canAddRow && invalidInput.isEmpty { addRow() }
            }
    }

    private func move(to cell: MarkdownCell) {
        selected = cell
        editing = cell
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation(); issue = nil }
        catch {
            issue = error.localizedDescription
            MarkdownLayout.log.info("Rejected Markdown table operation")
        }
    }

    private func addRow() {
        perform {
            try draft.insertRow(after: selected.row)
            move(to: MarkdownCell(row: selected.row + Layout.next, column: selected.column))
        }
    }

    private func addColumn() {
        perform {
            try draft.insertColumn(after: selected.column)
            move(to: MarkdownCell(row: selected.row, column: selected.column + Layout.next))
        }
    }

    private func remove(_ action: Removal) {
        let current = selected
        perform {
            switch action {
            case .row: try draft.removeRow(at: current.row)
            case .column: try draft.removeColumn(at: current.column)
            }
            move(to: MarkdownCell(row: min(current.row, draft.rows.count - Layout.next),
                                  column: min(current.column, draft.alignments.count - Layout.next)))
        }
    }

    private func paste() {
        perform {
            guard let text = NSPasteboard.general.string(forType: .string),
                  !text.isEmpty, text.utf8.count <= Policy.maxRecord else { throw Layout.clipboard }
            try draft.pasteTSV(text, row: selected.row, column: selected.column)
            editing = selected
            MarkdownLayout.log.info("Pasted tabular text into local table draft")
        }
    }

    private func apply() {
        guard invalidInput.isEmpty else { return }
        perform {
            try save(draft)
            dismiss()
        }
    }
}

extension MarkdownTable {
    /// A toolbar invocation in source mode should enter the corresponding
    /// cell. A delimiter-line selection edits the column's header.
    func cell(at position: Int, in source: String) -> MarkdownCell? {
        guard let index = lineRanges.firstIndex(where: { position <= NSMaxRange($0) }),
              (try? MarkdownPolicy.check(lineRanges[index], in: source)) != nil else { return nil }
        let line = lineRanges[index]
        let text = (source as NSString).substring(with: line)
        guard let fields = Self.fields(in: text), !fields.isEmpty else { return nil }
        let column = fields.firstIndex(where: { position <= line.location + NSMaxRange($0) }) ?? fields.count - 1
        let row = index >= GridMetrics.delimiter ? index - GridMetrics.delimiter : index
        return MarkdownCell(row: row, column: column)
    }
}
