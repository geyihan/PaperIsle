import SwiftUI
import IsleCore

enum TaskBoardCardPeekUI {
    static let width: CGFloat = 280
    static let openDelay = Duration.milliseconds(260)
    static let closeDelay = Duration.milliseconds(160)
    static let emptyTitle = "未命名任务"
    static let emptyProject = "未归属项目"
    static let unknownStatus = "状态未知"
    static let readOnlyHint = "只读预览，不会修改任务"
    static let titleLabel = "任务预览"
    static let separator = " · "
}

struct TaskBoardCardPeekData: Equatable, Sendable {
    let title: String
    let parent: String?
    let project: String
    let detailLines: [String]
    let status: String?

    init(row: TaskBoardScope.Card, detail: TaskBoardCardDetail?) {
        title = Self.normalized(row.item.title, fallback: TaskBoardCardPeekUI.emptyTitle)
        parent = Self.optional(row.parent)
        project = Self.normalized(row.item.project?.fullName ?? row.item.origin.label,
                                  fallback: TaskBoardCardPeekUI.emptyProject)
        detailLines = [detail?.schedule, detail?.slots, detail?.time, detail?.date].compactMap(Self.optional)
        if detailLines.isEmpty {
            let raw = row.finished ? TaskBoardPolicy.finished : (row.action?.boardLabel ?? PlanPolicy.unknown)
            status = Self.normalized(raw, fallback: TaskBoardCardPeekUI.unknownStatus)
        } else {
            status = nil
        }
    }

    var accessibilityLabel: String { TaskBoardCardPeekUI.titleLabel + TaskBoardCardPeekUI.separator + title }

    var accessibilityValue: String {
        var values = [parent, Optional(project)] + detailLines.map { Optional($0) }
        if let status { values.append(status) }
        let normalizedValues = values.compactMap(Self.optional)
        return normalizedValues.joined(separator: TaskBoardCardPeekUI.separator)
    }

    private static func optional(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalized(_ value: String, fallback: String) -> String {
        optional(value) ?? fallback
    }
}

/// Read-only information shown while the pointer rests on a task card.
/// Actions remain on the card so opening a peek never starts a write.
struct TaskBoardCardPeek: View {
    let row: TaskBoardScope.Card
    let detail: TaskBoardCardDetail?
    var hover: ((Bool) -> Void)? = nil
    var close: (() -> Void)? = nil

    var body: some View {
        let data = TaskBoardCardPeekData(row: row, detail: detail)
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text(verbatim: data.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if let parent = data.parent {
                Text(verbatim: parent)
                    .font(.caption)
                    .foregroundStyle(Ink.secondary)
            }
            Text(verbatim: data.project)
                .font(.caption)
                .foregroundStyle(Ink.secondary)
                .lineLimit(2)
            Divider()
            if data.detailLines.isEmpty {
                if let status = data.status { Text(verbatim: status).foregroundStyle(Ink.secondary) }
            } else {
                ForEach(data.detailLines.indices, id: \.self) { index in
                    Text(verbatim: data.detailLines[index])
                        .foregroundStyle(index == .zero ? Ink.primary : Ink.secondary)
                }
            }
        }
        .font(.callout)
        .frame(width: TaskBoardCardPeekUI.width, alignment: .leading)
        .padding(MistLayout.interval)
        .textSelection(.enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(data.accessibilityLabel))
        .accessibilityValue(Text(data.accessibilityValue))
        .accessibilityHint(Text(TaskBoardCardPeekUI.readOnlyHint))
        .onExitCommand { close?() }
        .onHover { hover?($0) }
    }
}
