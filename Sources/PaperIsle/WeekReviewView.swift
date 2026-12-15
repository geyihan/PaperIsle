import SwiftUI
import IsleCore

struct WeekReviewView: View {
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    let week: WeekSnapshot
    let previous: WeekSnapshot?
    let previousSaved: Bool
    @Binding var notes: WeekNotes
    @Binding var category: Category
    let anchor: UUID?
    let write: (WeekNotes.Field) -> Void
    let follow: (UUID) -> Void

    private enum Layout {
        static let notesWidth: CGFloat = 314, inset: CGFloat = 14, gap: CGFloat = 10
        static let small: CGFloat = 5, rowHeight: CGFloat = 35, radius: CGFloat = 7
        static let number: CGFloat = 25, dateWidth: CGFloat = 36, meter: CGFloat = 4
        static func writing(_ field: WeekNotes.Field) -> String { "润色\(field.rawValue)…" }
        static let current = "本周", archived = "上周快照", live = "上周实时"
        static let empty = "没有符合条件的任务"
        static let progressHelp = "完成率只计算计划内任务。已取消任务和临时工作单独列出。"
        static let delayHelp = "晚于原定日完成、未完成且已过原定日或截止时间，或计划日已推后。不同分类可以重叠。"
        static let move = "改期"
        static let inspect = "查看当前任务"
    }

    enum Category: String, CaseIterable {
        case all = "全部", open = "未完成", delayed = "延期", cancelled = "取消", extras = "临时完成"

        func count(_ stats: WeekTotals) -> Int {
            switch self {
            case .all: return stats.entryCount
            case .open: return stats.open
            case .delayed: return stats.delayed
            case .cancelled: return stats.cancelled
            case .extras: return stats.extras
            }
        }

        func matches(_ entry: WeekEntry) -> Bool {
            switch self {
            case .all: return true
            case .open: return entry.unfinished
            case .delayed: return entry.delay != .none
            case .cancelled: return entry.status == .cancelled
            case .extras: return entry.extra && entry.status == .done
            }
        }
    }

    @UIState private var noteIssue: String?

    var body: some View {
        HStack(spacing: .zero) {
            VStack(spacing: Layout.gap) {
                HStack(spacing: Layout.inset) {
                    progress(week.stats, title: Layout.current, primary: true)
                    progress(previous?.stats, title: previousSaved ? Layout.archived : Layout.live, primary: false)
                }
                .padding(.horizontal, Layout.small)
                HStack(spacing: .zero) {
                    ForEach(Category.allCases, id: \.self) { value in
                        categoryButton(value)
                    }
                }
                Divider()
                tasks
            }
            .padding(.horizontal, Layout.inset).padding(.top, Layout.inset)
            Divider()
            VStack(alignment: .leading, spacing: Layout.gap) {
                ForEach(WeekNotes.Field.allCases, id: \.self) { field($0) }
                if let noteIssue { Text(noteIssue).font(.caption).foregroundStyle(.red) }
            }
            .padding(Layout.inset).frame(width: Layout.notesWidth)
        }
        .id(week.id)
    }

    private func progress(_ stats: WeekTotals?, title: String, primary: Bool) -> some View {
        VStack(alignment: .leading, spacing: Layout.small) {
            HStack(alignment: .firstTextBaseline, spacing: Layout.small) {
                Text(title).font(.callout).foregroundStyle(Ink.secondary)
                Text(stats?.rate ?? PlanCalendarLayout.valueMissing)
                    .font(.system(size: Layout.number, weight: .semibold))
                    .foregroundStyle(primary ? Ink.primary : Ink.secondary)
                Spacer(minLength: .zero)
                if let stats, stats.total > .zero {
                    Text("\(stats.finished)/\(stats.total)").foregroundStyle(Ink.secondary)
                }
            }.lineLimit(1).monospacedDigit()
            GeometryReader { area in
                Capsule().fill(Ink.wash)
                    .overlay(alignment: .leading) {
                        Capsule().fill(primary ? Ink.accent : Ink.secondary)
                            .frame(width: area.size.width * (stats?.fraction ?? .zero))
                    }
            }.frame(height: Layout.meter)
        }.help(Layout.progressHelp)
    }

    private func categoryButton(_ value: Category) -> some View {
        let active = category == value
        return Button { category = value } label: {
            Text("\(value.rawValue) \(value.count(week.stats))")
                .font(.callout.weight(active ? .semibold : .regular)).monospacedDigit()
                .lineLimit(1).foregroundStyle(active ? Ink.accent : Ink.secondary)
                .padding(.horizontal, Layout.small).padding(.vertical, Layout.small)
                .frame(maxWidth: .infinity)
                .background(active ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: Layout.radius))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
        .help(value == .delayed ? Layout.delayHelp : value.rawValue)
    }

    @ViewBuilder private var tasks: some View {
        let rows = category == .all ? week.entries : week.entries.filter(category.matches)
        let days = PlanFilter(scope: .week, focus: week.start).dates
        if rows.isEmpty {
            Text(Layout.empty).foregroundStyle(Ink.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(rows) { entry in
                            Button { follow(entry.id) } label: {
                                taskLabel(entry, days: days)
                            }
                            .buttonStyle(.plain).accessibilityHint(Layout.inspect)
                            .help([entry.title, entry.origin.label, Layout.move + " \(entry.moveCount) 次",
                                   Layout.inspect].joined(separator: PlanCalendarLayout.separator))
                        }
                    }
                }.id(category)
                .onAppear {
                    if let anchor { proxy.scrollTo(anchor, anchor: .center) }
                }
            }
        }
    }

    private func taskLabel(_ entry: WeekEntry, days: [Date]) -> some View {
        HStack(spacing: Layout.small) {
            Text(days.indices.contains(entry.day) ? PlanCalendarLayout.weekday(days[entry.day]) : PlanCalendarLayout.valueMissing)
                .foregroundStyle(Ink.secondary).frame(width: Layout.dateWidth)
            Text(verbatim: entry.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if entry.extra { Text("临时").foregroundStyle(PlanCalendarLayout.amber) }
            if entry.delay != .none {
                Text(entry.delay.label).foregroundStyle(PlanCalendarLayout.amber)
            }
            Text(entry.status.label).foregroundStyle(entry.status == .doing ? Ink.accent : Ink.secondary)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Ink.secondary)
        }
        .frame(height: Layout.rowHeight).padding(.horizontal, Layout.small)
        .contentShape(Rectangle())
    }

    private func field(_ field: WeekNotes.Field) -> some View {
        let value = $notes[dynamicMember: field.key]
        return VStack(alignment: .leading, spacing: Layout.small) {
            HStack(spacing: Layout.small) {
                Text(field.rawValue).font(.headline)
                if appleWritingEnabled {
                    Button { write(field) } label: {
                        Label(Layout.writing(field), systemImage: AppleWritingUI.symbol).labelStyle(.iconOnly)
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .accessibilityLabel(Layout.writing(field)).help(Layout.writing(field))
                    .disabled(value.wrappedValue.clean.isEmpty)
                }
            }
            TextEditor(text: Binding(get: { value.wrappedValue }, set: { text in
                do {
                    try field.validate(text, allowEmpty: true)
                    value.wrappedValue = text
                    noteIssue = nil
                } catch { noteIssue = error.localizedDescription }
            }))
            .font(.body).scrollContentBackground(.hidden)
            .accessibilityLabel(field.rawValue)
            .padding(Layout.small).frame(maxHeight: .infinity)
            .overlay { RoundedRectangle(cornerRadius: Layout.radius).stroke(Ink.edge) }
        }
    }
}
