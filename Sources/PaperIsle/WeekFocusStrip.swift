import SwiftUI

enum WeekFocusModel {
    static let maxItems = PlanCapacitySettings.maxWeeklyFocus
    static let stripHeight: CGFloat = 32
    static let candidateLimit = 30

    static func trimmed(_ ids: [UUID], limit: Int = maxItems) -> [UUID] {
        var result = [UUID]()
        var seen = Set<UUID>()
        for id in ids {
            if seen.insert(id).inserted {
                result.append(id)
                if result.count == limit { break }
            }
        }
        return result
    }

    static func resolved(for weekStart: Date, preferences: PlanPreferences, items: [PlanItem]) -> [PlanItem] {
        guard let ids = preferences.weeklyFocus?[WeekPolicy.key(weekStart)], !ids.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: items.compactMap { item in
            item.missing || !item.status.countsAsWork ? nil : (item.id, item)
        })
        return trimmed(ids).compactMap { byID[$0] }
    }
}

struct WeekFocusStrip: View {
    let focusItems: [PlanItem]
    let runningIDs: Set<UUID>
    let candidates: [PlanItem]
    let hierarchy: PlannerListHierarchy
    let edit: (PlanItem) -> Void
    let toggleFocus: (PlanItem) -> Void
    @UIState private var picking = false

    private var focusIDs: Set<UUID> { Set(focusItems.map(\.id)) }
    private var canAddMore: Bool { focusItems.count < WeekFocusModel.maxItems }
    private var availableCandidates: [PlanItem] {
        candidates.filter { !$0.missing && $0.status.countsAsWork && !focusIDs.contains($0.id) }
    }

    var body: some View {
        if focusItems.isEmpty {
            addButton("设本周重点")
                .labelStyle(.iconOnly)
                .frame(width: ControlLayout.width, height: ControlLayout.height)
                .help("设本周重点")
        } else {
            HStack(spacing: MistLayout.gap) {
                Label("本周重点", systemImage: "star.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PlanCalendarLayout.amber)
                    .fixedSize()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: MistLayout.gap) {
                        ForEach(focusItems) { item in
                            focusPill(item)
                        }
                    }
                }
                if canAddMore {
                    addButton("添加")
                }
            }
            .padding(.horizontal, PlanCalendarLayout.columnInset)
            .frame(height: WeekFocusModel.stripHeight)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ControlLayout.radius)
                    .strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
                    .allowsHitTesting(false)
            }
        }
    }

    private func focusPill(_ item: PlanItem) -> some View {
        let status = item.displayedStatus(running: runningIDs.contains(item.id))
        let label = hierarchy.timelineLabel(item.title, for: item.id)
        return HStack(spacing: MistLayout.verticalInset) {
            Image(systemName: item.status == .done ? "checkmark.circle.fill" : (status == .doing ? "circle.lefthalf.filled" : "circle"))
                .font(.caption)
                .foregroundStyle(item.status == .done ? Ink.completion : (status == .doing ? PlanCalendarLayout.running : Ink.secondary))
            Button { edit(item) } label: {
                Text(verbatim: item.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(item.status == .done ? Ink.secondary : Ink.primary)
                    .strikethrough(item.status == .done)
                    .lineLimit(1)
                    .frame(maxWidth: 200, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help(label + PlanCalendarLayout.separator + status.label)
            .accessibilityLabel(label)
            .accessibilityValue(status.label)
            Button { toggleFocus(item) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Ink.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除本周重点 \(label)")
            .help("取消本周重点")
        }
        .padding(.horizontal, MistLayout.gap)
        .padding(.vertical, MistLayout.compact)
        .background(Ink.paper, in: Capsule())
        .overlay { Capsule().strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
    }

    private func addButton(_ title: String) -> some View {
        Button { picking = true } label: {
            Label(title, systemImage: focusItems.isEmpty ? "star" : "plus")
                .font(.caption)
                .foregroundStyle(Ink.accent)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(availableCandidates.isEmpty)
        .help(availableCandidates.isEmpty ? "当前本周没有可设为重点的任务" : "最多选择 \(WeekFocusModel.maxItems) 项本周重点")
        .popover(isPresented: $picking) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Text("选择本周重点（最多 \(WeekFocusModel.maxItems) 项）")
                    .font(.headline)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                        PlannerTaskRows(Array(availableCandidates.prefix(WeekFocusModel.candidateLimit)),
                                        hierarchy: hierarchy, item: \.self) { item in
                            Button {
                                toggleFocus(item)
                                if focusItems.count + 1 >= WeekFocusModel.maxItems { picking = false }
                            } label: {
                                HStack {
                                    Text(verbatim: item.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                    if let day = item.planned {
                                        Text(day.formatted(Desktop.dateFormat)).font(.caption).foregroundStyle(Ink.secondary)
                                    }
                                }
                                .padding(.vertical, MistLayout.compact)
                                .padding(.horizontal, MistLayout.gap)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
            .padding(MistLayout.interval)
            .frame(width: 280)
            .background(Ink.sheet)
        }
    }
}
