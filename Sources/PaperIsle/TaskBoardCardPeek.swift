import SwiftUI
import IsleCore

/// Read-only information shown while the pointer rests on a task card.
/// Actions remain on the card so opening a peek never starts a write.
struct TaskBoardCardPeek: View {
    let row: TaskBoardScope.Card
    let detail: TaskBoardCardDetail?
    var hover: ((Bool) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text(verbatim: row.item.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if let parent = row.parent, !parent.isEmpty {
                Text(verbatim: parent)
                    .font(.caption)
                    .foregroundStyle(Ink.secondary)
            }
            let project = row.item.project?.fullName ?? row.item.origin.label
            Text(verbatim: project)
                .font(.caption)
                .foregroundStyle(Ink.secondary)
                .lineLimit(2)
            Divider()
            if let schedule = detail?.schedule { Text(verbatim: schedule) }
            if let slots = detail?.slots { Text(verbatim: slots).foregroundStyle(Ink.secondary) }
            if let time = detail?.time { Text(verbatim: time).foregroundStyle(Ink.secondary) }
            if let date = detail?.date { Text(verbatim: date).foregroundStyle(Ink.secondary) }
            if detail?.schedule == nil, detail?.slots == nil, detail?.time == nil, detail?.date == nil {
                Text(row.finished ? TaskBoardPolicy.finished : (row.action?.boardLabel ?? PlanPolicy.unknown))
                    .foregroundStyle(Ink.secondary)
            }
        }
        .font(.callout)
        .frame(width: 280, alignment: .leading)
        .padding(MistLayout.interval)
        .textSelection(.enabled)
        .onHover { hover?($0) }
    }
}
