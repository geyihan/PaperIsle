import Foundation

/// Presentation only. Bulk operations always pass the original calendar IDs,
/// even if the account names or calendar titles are identical.
struct CalendarReadAccount: Identifiable, Sendable {
    struct Row: Identifiable, Sendable {
        let source: CalendarBusyFeed.Source
        let name: String
        var id: String { source.id }
    }

    let id: String
    let name: String
    let rows: [Row]
    var ids: [String] { rows.map(\.id) }

    static func groups(_ sources: [CalendarBusyFeed.Source]) throws -> [Self] {
        let groups = Dictionary(grouping: sources) { source in
            // Valid account identifiers cannot contain a control character.
            // A fallback for legacy rows must never merge with an EventKit account.
            source.accountID ?? MeetingPolicy.delimiter + (source.account ?? "")
        }
        var sections = [Self]()
        var names = [String: [String]]()
        for (id, calendars) in groups {
            try Task.checkCancellation()
            guard let first = calendars.first, calendars.allSatisfy({ $0.account == first.account }) else {
                throw CalendarIntegration.UI.unavailable
            }
            let account = first.account ?? AppleCalendarUI.other
            names[account, default: []].append(id)
            let titles = Dictionary(grouping: calendars) { $0.title ?? $0.label }
            let suffixes = try PlanProjectLabels.distinguish(titles.mapValues { $0.map(\.id) })
            let rows = calendars.map { source in
                Row(source: source, name: (source.title ?? source.label) + (suffixes[source.id] ?? ""))
            }
            sections.append(Self(id: id, name: account, rows: rows))
        }
        let suffixes = try PlanProjectLabels.distinguish(names)
        return sections.map {
            Self(id: $0.id, name: $0.name + (suffixes[$0.id] ?? ""), rows: $0.rows)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func matching(_ query: String) -> Self? {
        if query.isEmpty || name.localizedStandardContains(query) { return self }
        let matches = rows.filter { $0.name.localizedStandardContains(query) || $0.source.label.localizedStandardContains(query) }
        return matches.isEmpty ? nil : Self(id: id, name: name, rows: matches)
    }
}
