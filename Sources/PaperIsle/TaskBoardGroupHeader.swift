import SwiftUI

/// Window-local state. The same parent may be expanded in one lane and
/// collapsed in another. A nil lane represents the completion history.
struct TaskBoardFolds {
    private var groups = [TaskBoardLane?: Set<UUID>]()

    func collapsed(in lane: TaskBoardLane?) -> Set<UUID> {
        groups[lane] ?? []
    }

    mutating func toggle(_ id: UUID, in lane: TaskBoardLane?) {
        if groups[lane, default: []].remove(id) == nil { groups[lane, default: []].insert(id) }
    }

    mutating func retain(_ ids: Dictionary<UUID, String>.Keys) {
        guard !groups.isEmpty else { return }
        let available = Set(ids)
        groups = groups.compactMapValues { folded in
            let retained = folded.intersection(available)
            return retained.isEmpty ? nil : retained
        }
    }

    mutating func reveal(_ id: UUID, in lane: TaskBoardLane?, projection: TaskBoardProjection) {
        guard groups[lane]?.isEmpty == false, projection.displayed.contains(id) else { return }
        groups[lane]?.subtract(projection.ancestors(of: id, in: lane))
    }

    func hides(_ id: UUID, projection: TaskBoardProjection) -> Bool {
        let lane = projection.location[id]
        guard let folded = groups[lane], !folded.isEmpty else { return false }
        return !folded.isDisjoint(with: projection.ancestors(of: id, in: lane))
    }
}

struct TaskBoardGroupHeader: View {
    enum Scope {
        case column, section
        func count(_ value: Int) -> String {
            switch self {
            case .column: "本列 \(value) 项子任务"
            case .section: "本组 \(value) 项子任务"
            }
        }
    }
    private enum UI {
        static let open = "chevron.down", closed = "chevron.right"
        static let show = "展开子任务", hide = "收起子任务"
        static let expanded = "已展开", collapsed = "已收起"
        static func level(_ depth: Int) -> String { "第 \(depth + TaskBoardUI.single) 层" }
        static let lines = 2
    }

    let title: String
    let depth: Int
    let count: Int
    let collapsed: Bool
    var scope: Scope = .column
    let toggle: () -> Void

    var body: some View {
        let label = collapsed ? UI.show : UI.hide
        let description = [UI.level(depth), scope.count(count), collapsed ? UI.collapsed : UI.expanded]
            .joined(separator: PlanCalendarLayout.separator)
        Button(action: toggle) {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: collapsed ? UI.closed : UI.open)
                    .font(.caption.weight(.bold)).foregroundStyle(Ink.accent)
                    .frame(width: MistLayout.interval)
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    if depth >= TaskBoardIndent.maxLevels {
                        Text(verbatim: UI.level(depth)).font(.caption2).foregroundStyle(Ink.secondary)
                    }
                    Text(verbatim: title).font(.callout.weight(.semibold))
                        .foregroundStyle(Ink.primary).lineLimit(UI.lines).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                    .padding(.horizontal, MistLayout.gap).padding(.vertical, MistLayout.compact)
                    .background(Ink.sheet, in: Capsule())
            }
            .padding(.vertical, MistLayout.verticalInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: description))
        .accessibilityHint(Text(verbatim: label))
        .help([title, description, label].joined(separator: PlanCalendarLayout.separator))
    }
}

struct TaskBoardIndent: ViewModifier {
    static let maxLevels = 3
    let depth: Int
    let inset: CGFloat

    func body(content: Content) -> some View {
        if depth == .zero {
            content
        } else {
            let offset = CGFloat(min(depth, Self.maxLevels)) * inset
            content.padding(.leading, offset)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Ink.edge).frame(width: MistLayout.separator)
                        .padding(.leading, offset - inset + MistLayout.compact)
                        .allowsHitTesting(false)
                }
        }
    }
}
