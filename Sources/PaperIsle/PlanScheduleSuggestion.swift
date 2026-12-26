import SwiftUI

/// Suggestions stay opt-in in full editors so reopening a title never changes the schedule.
struct PlanScheduleSuggestion: View {
    let title: String
    let apply: (NaturalDateMatch) -> Void
    @UIState private var ignored: String?

    var body: some View {
        if title != ignored, let match = NaturalDateParser.parse(title) {
            HStack(spacing: MistLayout.gap) {
                if match.ambiguous {
                    Label("检测到多个日期，保留原文", systemImage: "calendar.badge.exclamationmark")
                } else if match.hasStructuredFields {
                    Label(match.summary(), systemImage: "calendar.badge.plus")
                    Button("填入排期") { apply(match) }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent)
                }
                Button("保留原文") { ignored = title }.buttonStyle(.plain)
            }
            .font(.caption).foregroundStyle(Ink.secondary)
        }
    }
}
