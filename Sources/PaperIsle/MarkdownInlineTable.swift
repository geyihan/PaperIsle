import AppKit
import OSLog
import IsleCore

enum MarkdownInlineTableAction {
    case replace(String), insertRow, insertColumn, removeRow, removeColumn

    func edit(in source: String, table: MarkdownTable, at cell: MarkdownCell) throws -> MarkdownEdit? {
        var draft = MarkdownTableDraft(table: table)
        guard draft.rows.indices.contains(cell.row), draft.rows[cell.row].indices.contains(cell.column),
              draft.alignments.indices.contains(cell.column) else { throw TableEditorPolicy.stale }
        switch self {
        case .replace(let value): draft.rows[cell.row][cell.column] = value
        case .insertRow: try draft.insertRow(after: cell.row)
        case .insertColumn: try draft.insertColumn(after: cell.column)
        case .removeRow: try draft.removeRow(at: cell.row)
        case .removeColumn: try draft.removeColumn(at: cell.column)
        }
        return try draft.edit(in: source, selection: table.range, replacing: table)
    }
}

@MainActor final class MarkdownInlineTable: NSObject, NSTextFieldDelegate {
    private enum Labels {
        static let edit = "编辑单元格"
        static let sheet = "编辑整张表格…"
        static let insertRow = "在下方插入行", insertColumn = "在右侧插入列"
        static let removeRow = "删除当前行", removeColumn = "删除当前列"
        static let hint = "回车确认，Tab 切换单元格，Esc 取消"
        static func position(_ cell: MarkdownCell) -> String {
            "第 \(cell.row + 1) 行，第 \(cell.column + 1) 列"
        }
    }

    private enum Choice {
        case edit, sheet, change(MarkdownInlineTableAction)
    }

    private struct MenuItem {
        let request: MarkdownTableRequest
        let choice: Choice
    }

    private weak var owner: MarkdownTextView?
    private var request: MarkdownTableRequest?
    private var field: NSTextField?
    private var committing = false
    var active: Bool { field != nil }

    private func capture(_ hit: MarkdownGrid.Hit, in view: MarkdownTextView) -> MarkdownTableRequest? {
        guard let session = view.delegate as? MarkdownSession, session.writingTarget === view,
              !session.hasPendingInput, session.table == nil, session.writing == nil, !session.finding,
              view.typography.live, view.selectedRanges.count == 1,
              view.typography.grids.contains(where: { $0.range == hit.range }),
              // During deferred layout an otherwise stable grid may have an
              // offset. Resolve its current absolute range before writing.
              let table = try? MarkdownTable.parse(view.string).first(where: { $0.range == hit.range }),
              table.rows.indices.contains(hit.cell.row),
              table.alignments.indices.contains(hit.cell.column) else { return nil }
        owner = view
        return MarkdownTableRequest(revision: session.writingRevision, source: view.string,
                                    selection: view.selectedRange(), table: table, cell: hit.cell)
    }

    private func current(_ request: MarkdownTableRequest) -> MarkdownSession? {
        guard let view = owner, let session = view.delegate as? MarkdownSession,
              session.writingTarget === view, view.typography.live, !session.finding,
              session.table == nil, session.writing == nil, session.writingRevision == request.revision,
              view.selectedRanges.count == 1, view.selectedRange() == request.selection,
              view.string.utf8.elementsEqual(request.source.utf8) else { return nil }
        return session
    }

    func begin(_ hit: MarkdownGrid.Hit, in view: MarkdownTextView) {
        guard !active, let request = capture(hit, in: view), let table = request.table,
              let rect = MarkdownGrid(table).rect(for: hit.cell, in: view) else { return }
        view.wiki.dismiss()
        view.selectionTools.dismiss()
        let field = NSTextField(string: table.rows[hit.cell.row][hit.cell.column])
        field.delegate = self
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = view.theme.palette?.canvas ?? .textBackgroundColor
        field.textColor = view.theme.palette?.body ?? .labelColor
        let title = hit.cell.row == .zero
        field.font = view.theme.palette?.font(size: GridMetrics.pointSize, strong: title, serif: false)
            ?? .systemFont(ofSize: GridMetrics.pointSize, weight: title ? .semibold : .regular)
        switch table.alignments[hit.cell.column] {
        case .natural: field.alignment = .natural
        case .left: field.alignment = .left
        case .right: field.alignment = .right
        case .center: field.alignment = .center
        }
        field.toolTip = Labels.hint
        field.setAccessibilityLabel(Labels.position(hit.cell))
        self.request = request
        self.field = field
        field.frame = fieldFrame(rect, field: field)
        view.addSubview(field)
        view.scrollToVisible(rect)
        if let window = view.window {
            guard window.makeFirstResponder(field) else { close(); return }
            // selectText(_:) would start a second editing session, causing
            // AppKit to end the first and remove this very overlay.
            field.currentEditor()?.selectedRange = NSRange(location: .zero, length: field.stringValue.utf16.count)
        }
        (view.delegate as? MarkdownSession)?.reportInlineTable(nil)
    }

    private func fieldFrame(_ rect: NSRect, field: NSTextField) -> NSRect {
        let inset = max(GridMetrics.line, (rect.height - field.intrinsicContentSize.height) / 2)
        return rect.insetBy(dx: GridMetrics.line, dy: inset)
    }

    func layout(in view: MarkdownTextView) {
        guard let field, let request, !committing,
              let grid = view.typography.grids.first(where: { $0.range == request.table?.range }),
              let rect = grid.rect(for: request.cell, in: view) else { return }
        let next = fieldFrame(rect, field: field)
        if field.frame != next { field.frame = next }
    }

    // Use the same checked, undoable replacement as the full table sheet.
    // The field editor owns its IME buffer until macOS finishes composition.
    private func apply(_ action: MarkdownInlineTableAction, to request: MarkdownTableRequest) -> Bool {
        guard let view = owner, let table = request.table, !committing else { return false }
        committing = true
        defer { committing = false }
        do {
            guard let session = current(request) else { throw TableEditorPolicy.stale }
            if let change = try action.edit(in: request.source, table: table, at: request.cell) {
                try session.applyTableChange(change, replacing: true, in: view)
                MarkdownLayout.log.info("Applied inline Markdown table edit")
            }
            session.reportInlineTable(nil)
            return true
        } catch {
            (view.delegate as? MarkdownSession)?.reportInlineTable(error)
            MarkdownLayout.log.info("Rejected inline Markdown table edit")
            return false
        }
    }

    private func close() {
        let previous = field
        field = nil
        request = nil
        previous?.delegate = nil
        previous?.abortEditing()
        previous?.removeFromSuperview()
    }

    @discardableResult func finish() -> Bool {
        guard let field, let request else { return true }
        let editor = field.currentEditor() as? NSTextView
        guard editor?.hasMarkedText() != true,
              apply(.replace(editor?.string ?? field.stringValue), to: request) else { return false }
        close()
        return true
    }

    func control(_ control: NSControl, textShouldEndEditing editor: NSText) -> Bool {
        guard control === field, let request else { return true }
        guard (editor as? NSTextView)?.hasMarkedText() != true else { return false }
        return apply(.replace(editor.string), to: request)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard notification.object as? NSTextField === field else { return }
        close()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === field, let view = owner, let request, let table = request.table,
              !textView.hasMarkedText() else { return false }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            close()
            (view.delegate as? MarkdownSession)?.reportInlineTable(nil)
            view.window?.makeFirstResponder(view)
            return true
        }
        let forward = selector == #selector(NSResponder.insertTab(_:))
        let backward = selector == #selector(NSResponder.insertBacktab(_:))
        guard forward || backward || selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        guard finish() else { return true }
        view.window?.makeFirstResponder(view)
        if forward || backward {
            let width = table.alignments.count
            let index = request.cell.row * width + request.cell.column + (forward ? 1 : -1)
            if index >= .zero, index < table.rows.count * width,
               let grid = view.typography.grids.first(where: { $0.range.location == table.range.location }) {
                let next = MarkdownCell(row: index / width, column: index % width)
                begin(.init(range: grid.range, cell: next), in: view)
            }
        }
        return true
    }

    func menu(for event: NSEvent, in view: MarkdownTextView) -> NSMenu? {
        guard finish(), view.isEditable, view.typography.live,
              let hit = MarkdownGrid.draw(view.typography.grids, in: view, dirty: view.visibleRect, theme: view.theme,
                                          hit: view.convert(event.locationInWindow, from: nil)) else { return nil }
        return menu(at: hit, in: view)
    }

    func menu(at hit: MarkdownGrid.Hit, in view: MarkdownTextView) -> NSMenu? {
        guard let request = capture(hit, in: view), let table = request.table else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ choice: Choice, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: #selector(performItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuItem(request: request, choice: choice)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add(Labels.edit, .edit)
        add(Labels.sheet, .sheet)
        menu.addItem(.separator())
        add(Labels.insertRow, .change(.insertRow), enabled: table.rows.count < MarkdownTablePolicy.maxRows)
        add(Labels.insertColumn, .change(.insertColumn), enabled: table.alignments.count < MarkdownTablePolicy.maxColumns)
        menu.addItem(.separator())
        add(Labels.removeRow, .change(.removeRow), enabled: hit.cell.row != .zero)
        add(Labels.removeColumn, .change(.removeColumn), enabled: table.alignments.count > 1)
        return menu
    }

    @objc func performItem(_ sender: NSMenuItem) {
        guard !active, sender.isEnabled, let item = sender.representedObject as? MenuItem,
              let view = owner, let table = item.request.table, let session = current(item.request) else { return }
        let hit = MarkdownGrid.Hit(range: table.range, cell: item.request.cell)
        switch item.choice {
        case .change(let action):
            view.window?.makeFirstResponder(view)
            _ = apply(action, to: item.request)
        case .edit: begin(hit, in: view)
        case .sheet: session.openTable(at: hit)
        }
    }
}
