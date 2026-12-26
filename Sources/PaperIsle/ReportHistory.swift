import SwiftUI
import IsleCore

enum ReportHistoryUI {
    static let title = "版本历史"
    static let before = "从"
    static let after = "到"
    static let restore = "恢复左侧版本"
    static let latest = "当前稿"
    static let close = "关闭"
    static let equal = "两版可见正文相同。范围内的选项和手写字段也会随恢复一起替换。"
    static let missing = "部分预览尚未生成。两版的内容或选择不同，只能比较已保存的文字。"
    static let grouped = "长文按变更区块展示。"
    static let unavailable = "版本或资料来源已变化，请重新打开报告。"
    static let size = CGSize(width: 640, height: 404)
    static let manual = "手写内容"
    static let limit = "恢复会新增一版，可从版本历史恢复此前的稿件。最多保留 \(ReportPolicy.maxHistory) 个历史版本。"
}

extension ReportEntry {
    private var visibleManual: String {
        if case .delivery(let draft) = content {
            return draft.selection.layout?.contains(.summary) == false ? "" : manual
        }
        if case .daily(let draft) = content {
            return [layout?.contains(.summary) != false && !draft.derivedSummary ? draft.summary : "",
                    layout?.contains(.next) != false && draft.options.includeUpcoming ? draft.options.upcomingNote : ""]
                .filter { !$0.isEmpty }.joined(separator: PlanReport.Format.paragraph)
        }
        return layout?.contains(.summary) == false ? "" : manual
    }

    func compared(to entry: Self) -> HistoryComparison {
        guard deliveryAudience == entry.deliveryAudience else {
            return HistoryComparison(previous: Document(title: ReportHistoryUI.title, body: ""),
                                     current: Document(title: ReportHistoryUI.title, body: ""))
        }
        func document(_ value: Self) -> Document {
            var text = value.snapshot ?? value.composition ?? value.visibleManual
            if value.snapshot != nil && self.snapshot == entry.snapshot && self.visibleManual != entry.visibleManual {
                text += PlanReport.Format.paragraph + ReportHistoryUI.manual + PlanReport.Format.paragraph + value.visibleManual
            }
            return Document(title: ReportHistoryUI.title, body: text)
        }
        return HistoryComparison(previous: document(self), current: document(entry))
    }
}

struct ReportHistory: View {
    private typealias UI = ReportHistoryUI
    @ObservedObject var model: Workspace
    let book: ReportJournal
    let verify: (ReportEntry) throws -> Void
    let restore: (ReportEntry) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var left: UUID
    @UIState private var right: UUID
    @UIState private var diff: HistoryComparison?
    @UIState private var error: String?
    @UIState private var confirm = false

    init(model: Workspace, book: ReportJournal, verify: @escaping (ReportEntry) throws -> Void,
         restore: @escaping (ReportEntry) throws -> Void) {
        self.model = model
        self.book = book
        self.verify = verify
        self.restore = restore
        _left = UIState(initialValue: book.visibleHistory.last?.id ?? book.current.id)
        _right = UIState(initialValue: book.current.id)
    }

    private var versions: [ReportEntry] { [book.current] + book.visibleHistory.reversed() }

    private var incomplete: Bool {
        guard let a = versions.first(where: { $0.id == left }),
              let b = versions.first(where: { $0.id == right }) else { return false }
        guard a.snapshot == nil || b.snapshot == nil else { return false }
        if a.layout != b.layout || a.composition != b.composition { return true }
        if case .delivery(let left) = a.content, case .delivery(let right) = b.content {
            return left.selection != right.selection
        }
        return a.content != b.content
    }

    private func picker(_ label: String, _ selection: Binding<UUID>) -> some View {
        Picker(label, selection: selection) {
            ForEach(versions) { item in
                let name = item.id == book.current.id ? UI.latest :
                    item.saved.formatted(date: .abbreviated, time: .standard)
                Text(name).tag(item.id)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ReportDraftUI.gap) {
            HStack {
                Text(UI.title).font(.headline)
                Spacer()
                Button(UI.close) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack { picker(UI.before, $left); picker(UI.after, $right) }
            if incomplete, diff?.identical == false, error == nil { Text(UI.missing).font(.caption) }
            Group {
                if let error { Text(error).foregroundStyle(.red) }
                else if let diff {
                    if diff.identical { Text(incomplete ? UI.missing : UI.equal) }
                    else {
                        ScrollView {
                            LazyVStack(alignment: .leading) {
                                if diff.grouped { Text(UI.grouped).foregroundStyle(.secondary) }
                                ForEach(diff.lines) { line in
                                    ReportDiffRow(line: line, counterpart: Self.pair(line, in: diff))
                                }
                            }
                        }
                    }
                } else { ProgressView() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Text(UI.limit).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(UI.restore) { confirm = true }
                    .disabled(left == book.current.id || diff == nil || error != nil)
            }
        }.padding().frame(width: UI.size.width, height: UI.size.height)
        .textSelection(.disabled)
        .task {
            guard versions.contains(where: { $0.source.links != nil }) else { return }
            do { try await model.plans.taskLinks.monitorRevision() }
            catch { if !Task.isCancelled { dismiss() } }
        }
        .onChange(of: model.shelves.map(CustomerWorkbenchDocuments.Revision.init)) { _, _ in
            do {
                for version in versions where (version.id == left || version.id == right) && version.source.links != nil {
                    try verify(version)
                }
            } catch {
                diff = nil
                confirm = false
                self.error = UI.unavailable
            }
        }
        .task(id: [left, right]) {
            diff = nil
            error = nil
            guard let a = versions.first(where: { $0.id == left }),
                  let b = versions.first(where: { $0.id == right }) else { return }
            do {
                try verify(a)
                if a.source != b.source { try verify(b) }
                let next = await Task.detached { a.compared(to: b) }.value
                guard !Task.isCancelled else { return }
                try verify(a)
                if a.source != b.source { try verify(b) }
                diff = next
            } catch { self.error = UI.unavailable }
        }
        .alert(UI.restore, isPresented: $confirm) {
            Button(UI.restore) {
                guard let item = book.history.first(where: { $0.id == left }) else { return }
                do {
                    try restore(item)
                    dismiss()
                } catch { self.error = UI.unavailable }
            }
            Button(ReportDraftUI.cancel, role: .cancel) {}
        } message: { Text(UI.limit) }
    }

    private static func pair(_ line: HistoryComparison.Line, in diff: HistoryComparison) -> String? {
        guard !diff.grouped, line.kind != .same else { return nil }
        let index = line.kind == .added ? line.id - 1 : line.id + 1
        guard diff.lines.indices.contains(index) else { return nil }
        let other = diff.lines[index]
        return other.kind != .same && other.kind != line.kind ? other.content : nil
    }
}
