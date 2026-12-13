import SwiftUI
import IsleCore
import OSLog

struct WeekArchiveView: View {
    let snapshots: [WeekSnapshot]
    let selected: Date
    let onSelect: (Date) -> Void

    private enum Layout {
        static let size = CGSize(width: 368, height: 340)
        static let inset: CGFloat = 14, gap: CGFloat = 9, small: CGFloat = 4
        static let rowHeight: CGFloat = 54, lineLimit = 1
        static let title = "已保存的周复盘", search = "搜索日期、复盘文字或任务标题"
        static let filter = "筛选周复盘", clear = "清除搜索", rate = "计划完成率"
        static let empty = "还没有保存周复盘", noMatch = "没有符合条件的周复盘"
        static let log = Logger(subsystem: Policy.subsystem, category: "week-archive")
    }

    private struct Request: Equatable, Sendable {
        var query = ""
        var filter = WeekArchive.Filter.all
    }

    @UIState private var request = Request()
    @UIState private var rendered: Request?
    @UIState private var submitted: Request?
    @UIState private var index: WeekArchive?
    @UIState private var rows = [WeekArchive.Row]()
    @UIState private var issue: String?
    @UIState private var hovered: Date?
    @FocusState private var focused: Bool

    init(snapshots: [WeekSnapshot], selected: Date, onSelect: @escaping (Date) -> Void) {
        self.snapshots = snapshots
        self.selected = selected
        self.onSelect = onSelect
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(Layout.title).font(.headline)
                Spacer()
                if rendered == request, issue == nil {
                    Text("\(rows.count) 周").font(.callout).foregroundStyle(Ink.secondary)
                }
            }
            search
            Picker(Layout.filter, selection: $request.filter) {
                ForEach(WeekArchive.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            Divider()
            results.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .monospacedDigit()
        .padding(Layout.inset)
        .frame(width: Layout.size.width, height: Layout.size.height)
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
        .onAppear { focused = true }
        .onChange(of: request) { _, latest in
            if submitted != latest { submitted = nil }
        }
        .task(id: request) { await load(request) }
    }

    private var search: some View {
        HStack(spacing: Layout.gap) {
            Image(systemName: "magnifyingglass").foregroundStyle(Ink.secondary)
            TextField(Layout.search, text: $request.query)
                .textFieldStyle(.plain).focused($focused)
                .onSubmit {
                    if rendered != request { submitted = request }
                    else if issue == nil, let first = rows.first { onSelect(first.start) }
                }
            if !request.query.isEmpty {
                IconButton("xmark.circle.fill", Layout.clear) { request.query = ""; focused = true }
            }
        }
        .padding(.leading, Layout.gap)
        .frame(height: PlannerLayout.stripHeight)
        .overlay {
            RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
        }
    }

    @ViewBuilder private var results: some View {
        if rendered != request {
            ProgressView().controlSize(.small)
        } else if let issue {
            Text(issue).font(.callout).foregroundStyle(.red)
        } else if rows.isEmpty {
            Text(snapshots.isEmpty ? Layout.empty : Layout.noMatch).foregroundStyle(Ink.secondary)
        } else {
            ScrollView {
                LazyVStack(spacing: MistLayout.compact) {
                    ForEach(rows) { row in entry(row) }
                }
            }
        }
    }

    private func entry(_ row: WeekArchive.Row) -> some View {
        let current = row.start == selected
        return Button {
            onSelect(row.start)
        } label: {
            HStack(spacing: Layout.gap) {
                VStack(alignment: .leading, spacing: Layout.small) {
                    Text(verbatim: row.range).fontWeight(.medium)
                    Text("未完成 \(row.stats.open) 项 · 延期 \(row.stats.delayed) 项")
                        .font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                VStack(alignment: .trailing, spacing: Layout.small) {
                    Text(row.stats.rate).fontWeight(.semibold)
                    Text(Layout.rate).font(.callout).foregroundStyle(Ink.secondary)
                }
            }
            .lineLimit(Layout.lineLimit)
            .foregroundStyle(current ? Ink.accent : Ink.primary)
            .padding(.horizontal, Layout.gap)
            .frame(height: Layout.rowHeight)
            .background(current ? Ink.selected : hovered == row.start ? Ink.wash : .clear,
                        in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
        .onHover { inside in hovered = inside ? row.start : nil }
    }

    private func load(_ input: Request) async {
        let work = Task.detached(priority: .userInitiated) { [index, snapshots] in
            if !input.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            let archive = try index ?? WeekArchive(snapshots: snapshots)
            return (archive, try archive.search(input.query, filter: input.filter))
        }
        do {
            let (archive, results) = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                            onCancel: { work.cancel() })
            guard !Task.isCancelled, input == request else { return }
            index = archive
            rows = results
            issue = nil
            hovered = nil
            rendered = input
            Layout.log.debug("Weekly archive filtered, weeks=\(results.count, privacy: .public)")
            if submitted == input {
                submitted = nil
                if let first = results.first { onSelect(first.start) }
            }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == request else { return }
            issue = error.localizedDescription
            submitted = nil
            rendered = input
            Layout.log.error("Weekly archive search rejected")
        }
    }
}
