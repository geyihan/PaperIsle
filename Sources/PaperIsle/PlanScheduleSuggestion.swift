import SwiftUI

/// Suggestions stay opt-in in full editors so reopening a title never changes the schedule.
struct PlanScheduleSuggestion: View {
    let title: String
    let apply: (NaturalDateMatch) -> Void
    @UIState private var ignoredFragments: Set<String> = []

    var body: some View {
        Group {
            if let match = NaturalDateParser.parse(title, ignoring: ignoredFragments) {
                HStack(spacing: MistLayout.gap) {
                    if match.ambiguous {
                        Label("检测到多个日期，保留原文", systemImage: "calendar.badge.exclamationmark")
                    } else if match.hasStructuredFields {
                        Label(match.summary(), systemImage: "calendar.badge.plus")
                        Button("填入排期") { apply(match) }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent)
                    }
                    Button("保留原文") {
                        ignoredFragments.formUnion(match.matchedFragments)
                    }.buttonStyle(.plain)
                }
                .font(.caption).foregroundStyle(Ink.secondary)
            }
        }
        .onChange(of: title) { _, newTitle in
            let pruned = ignoredFragments.filter { newTitle.contains($0) }
            if pruned != ignoredFragments {
                ignoredFragments = pruned
            }
        }
    }
}
