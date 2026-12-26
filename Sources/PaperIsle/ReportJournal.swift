import Foundation

internal enum ReportPolicy: Error, Equatable, Sendable {
    case invalid

    static let legacy = 1
    static let schema = 2
    static let maxHistory: Int = 32
}

internal struct ReportJournal: Codable, Sendable, Identifiable {
    private(set) var schema: Int
    private(set) var id: UUID
    // The persisted UUID is retained for schema compatibility. Optimistic writes
    // also compare the exact bytes that produced the editor or listing.
    struct Revision: Equatable, Sendable {
        let id: UUID
        let digest: Data
    }
    private enum CodingKeys: String, CodingKey {
        case schema, id, token = "revision", current, history
    }
    private var token: UUID
    private var digest = Data()
    var revision: Revision { Revision(id: token, digest: digest) }

    mutating func bind(to bytes: Data) {
        digest = ReportSourceStamp.digest(bytes)
    }
    var current: ReportEntry
    var history: [ReportEntry]

    init(id: UUID, current: ReportEntry) throws {
        self.schema = current.requiresCurrentSchema ? ReportPolicy.schema : ReportPolicy.legacy
        self.id = id
        self.token = UUID()
        self.current = current
        self.history = []
        try validate()
    }

    func validate() throws {
        guard schema == ReportPolicy.schema || (schema == ReportPolicy.legacy &&
            !current.requiresCurrentSchema && !history.contains(where: \.requiresCurrentSchema)) else {
            throw ReportPolicy.invalid
        }
        guard history.count <= ReportPolicy.maxHistory else {
            throw ReportPolicy.invalid
        }

        try current.validate()
        var seenIDs: Set<UUID> = [current.id]
        seenIDs.reserveCapacity(history.count + 1)

        for entry in history {
            try entry.validate()
            guard entry.context == current.context else {
                throw ReportPolicy.invalid
            }
            guard seenIDs.insert(entry.id).inserted else {
                throw ReportPolicy.invalid
            }
        }
    }

    mutating func replace(_ next: ReportEntry, checkpoint: Bool) throws {
        var candidate = self
        guard next.context == candidate.current.context else {
            throw ReportPolicy.invalid
        }
        if checkpoint {
            candidate.history.append(candidate.current)
            let limit = max(0, ReportPolicy.maxHistory)
            let overflow = candidate.history.count - limit
            if overflow > 0 {
                candidate.history.removeFirst(overflow)
            }
        }
        candidate.current = next
        if next.requiresCurrentSchema && candidate.schema == ReportPolicy.legacy {
            // Leave the original readable by 0.67.0, even when a template is
            // applied to a report that already has checkpoints.
            candidate.id = UUID()
            candidate.schema = ReportPolicy.schema
        }
        candidate.token = UUID()
        candidate.digest = Data()
        try candidate.validate()
        self = candidate
    }
}
