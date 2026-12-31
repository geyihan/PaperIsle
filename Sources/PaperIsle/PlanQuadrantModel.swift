import Foundation
import IsleCore

enum PlanQuadrant: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case q1, q2, q3, q4

    var id: Self { self }

    var title: String {
        switch self {
        case .q1: "重要且紧急"
        case .q2: "重要不紧急"
        case .q3: "紧急不重要"
        case .q4: "不重要不紧急"
        }
    }

    var numeral: String {
        switch self {
        case .q1: "I"
        case .q2: "II"
        case .q3: "III"
        case .q4: "IV"
        }
    }

    static func matching(_ name: String) -> Self? {
        let tokens = Matching.tokens(for: name)
        guard !tokens.isEmpty else { return nil }
        if let direct = Matching.aliases[tokens.joined()] { return direct }
        guard tokens.count >= 2 else { return nil }
        if let q = Matching.aliases[tokens[0]], Matching.aliases[tokens.dropFirst().joined()] == q { return q }
        if let q = Matching.aliases[tokens[tokens.count - 1]], Matching.aliases[tokens.dropLast().joined()] == q { return q }
        return nil
    }

    private enum Matching {
        private static let separators = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)

        static let aliases: [String: PlanQuadrant] = [
            "q1": .q1, "p1": .q1, "i": .q1, "ⅰ": .q1, "quadrant1": .q1,
            "一象限": .q1, "第一象限": .q1, "第1象限": .q1, "第i象限": .q1, "象限一": .q1, "象限1": .q1, "象限i": .q1,
            "重要且紧急": .q1, "紧急且重要": .q1, "重要紧急": .q1, "紧急重要": .q1,
            "重要又紧急": .q1, "紧急又重要": .q1, "重要并紧急": .q1, "紧急并重要": .q1,
            "重要和紧急": .q1, "紧急和重要": .q1, "重要与紧急": .q1, "紧急与重要": .q1,
            "既重要又紧急": .q1, "既紧急又重要": .q1, "重要而且紧急": .q1, "紧急而且重要": .q1,
            "q2": .q2, "p2": .q2, "ii": .q2, "ⅱ": .q2, "quadrant2": .q2,
            "二象限": .q2, "第二象限": .q2, "第2象限": .q2, "第ii象限": .q2, "象限二": .q2, "象限2": .q2, "象限ii": .q2,
            "重要不紧急": .q2, "不紧急重要": .q2, "重要但不紧急": .q2, "重要而不紧急": .q2,
            "重要且不紧急": .q2, "重要非紧急": .q2, "不紧急但重要": .q2, "不紧急而重要": .q2,
            "不紧急且重要": .q2, "非紧急重要": .q2, "非紧急但重要": .q2, "非紧急且重要": .q2,
            "q3": .q3, "p3": .q3, "iii": .q3, "ⅲ": .q3, "quadrant3": .q3,
            "三象限": .q3, "第三象限": .q3, "第3象限": .q3, "第iii象限": .q3, "象限三": .q3, "象限3": .q3, "象限iii": .q3,
            "紧急不重要": .q3, "不重要紧急": .q3, "紧急但不重要": .q3, "紧急而不重要": .q3,
            "紧急且不重要": .q3, "紧急非重要": .q3, "不重要但紧急": .q3, "不重要而紧急": .q3,
            "不重要且紧急": .q3, "非重要紧急": .q3, "非重要但紧急": .q3, "非重要且紧急": .q3,
            "q4": .q4, "p4": .q4, "iv": .q4, "ⅳ": .q4, "quadrant4": .q4,
            "四象限": .q4, "第四象限": .q4, "第4象限": .q4, "第iv象限": .q4, "象限四": .q4, "象限4": .q4, "象限iv": .q4,
            "不重要不紧急": .q4, "不紧急不重要": .q4, "不重要也不紧急": .q4, "不紧急也不重要": .q4,
            "不重要且不紧急": .q4, "不紧急且不重要": .q4, "不重要又不紧急": .q4, "不紧急又不重要": .q4,
            "既不重要也不紧急": .q4, "既不紧急也不重要": .q4, "非重要非紧急": .q4, "非紧急非重要": .q4,
            "不重要非紧急": .q4, "非重要不紧急": .q4, "不紧急非重要": .q4, "非紧急不重要": .q4
        ]

        static func tokens(for raw: String) -> [String] {
            raw.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
                .components(separatedBy: separators)
                .filter { !$0.isEmpty }
        }
    }
}

enum PlanQuadrantGroupMode: String, Codable, CaseIterable, Sendable {
    case project = "按项目"
    case dueDate = "按截止日"
    case flat = "平铺"
}

enum PlanQuadrantHorizon: String, Codable, CaseIterable, Sendable {
    case allActive = "全部待办"
    case today = "今天"
    case nextSevenDays = "近七天"
    case currentWeek = "本周"
    case noDate = "无日期"
}

/// Controls how a quadrant is calculated. The legacy tag mode remains the
/// default so archives written before 1.0.4 keep their existing meaning.
enum PlanQuadrantClassificationMode: String, Codable, CaseIterable, Sendable {
    case tags = "标签映射"
    case deadline = "标签重要性与截止日"
    case flaggedDeadline = "旗标重要性与截止日"

    var title: String { rawValue }
    var hint: String {
        switch self {
        case .tags: "按四个象限标签分类，兼容现有 OmniFocus 写回。"
        case .deadline: "重要性使用配置标签，紧急性由截止日窗口计算。规则只影响显示，写回仍使用已绑定标签。"
        case .flaggedDeadline: "重要性使用 OmniFocus 旗标或配置标签，紧急性由截止日窗口计算。规则只影响显示，写回仍使用已绑定标签。"
        }
    }
}

/// Rules used by non-legacy quadrant projections. IDs are stable task facet
/// identifiers. The projection still returns PlanQuadrant and never mutates a
/// task merely because a rule view classified it.
struct PlanQuadrantRuleConfig: Codable, Hashable, Sendable {
    static let defaultUrgentWithinDays = 2
    static let urgentWindow = 1...PlanPolicy.maxYear - PlanPolicy.minYear

    var mode: PlanQuadrantClassificationMode = .tags
    var importantTagIDs: [String] = []
    var urgentWithinDays: Int = defaultUrgentWithinDays

    var hint: String { mode.hint }

    func classify(item: PlanItem, catalog: OmniCatalog?, today: Date, effectiveDue: Date? = nil) -> PlanQuadrant {
        guard mode != .tags else { return .q4 }
        let calendar = PlanPolicy.calendar
        let start = calendar.startOfDay(for: today)
        let urgentEnd = calendar.date(byAdding: .day, value: urgentWithinDays + 1, to: start)
        let urgent = (effectiveDue ?? item.due).map { due in
            due < start || (urgentEnd.map { due < $0 } ?? false)
        } ?? false
        let taggedImportant = !importantTagIDs.isEmpty && item.tags.contains { importantTagIDs.contains($0.id) }
        let important = taggedImportant || (mode == .flaggedDeadline && PlanTimeModel.isFlagged(item, catalog: catalog))
        switch (important, urgent) {
        case (true, true): return .q1
        case (true, false): return .q2
        case (false, true): return .q3
        case (false, false): return .q4
        }
    }

    func validate() throws {
        guard importantTagIDs.count <= PlanPolicy.maxTags,
              Set(importantTagIDs).count == importantTagIDs.count,
              importantTagIDs.allSatisfy(TaskLinkPolicy.validID),
              Self.urgentWindow.contains(urgentWithinDays) else { throw PlanPolicy.invalid }
        if mode == .tags {
            guard importantTagIDs.isEmpty else { throw PlanPolicy.invalid }
        }
    }
}

struct PlanQuadrantConfig: Codable, Hashable, Sendable {
    /// The model initializer remains broad so projections and decoded archives
    /// keep their established semantics. New UI setup uses `newSetupHorizon`.
    static let defaultHorizon: PlanQuadrantHorizon = .allActive
    static let newSetupHorizon: PlanQuadrantHorizon = .today
    static let legacyDecodedHorizon: PlanQuadrantHorizon = .allActive

    var parentTagID: String?
    var tagIDs: [PlanQuadrant: String] = [:]
    var groupMode: PlanQuadrantGroupMode = .project
    var horizon: PlanQuadrantHorizon = defaultHorizon
    var showCompleted = true
    var hideUnavailable = false
    var showUnassignedRail = false
    /// Missing in pre-1.0.4 archives. Decoding defaults to the legacy tag mode.
    var classification = PlanQuadrantRuleConfig()

    init(parentTagID: String? = nil, tagIDs: [PlanQuadrant: String] = [:],
         groupMode: PlanQuadrantGroupMode = .project, horizon: PlanQuadrantHorizon = defaultHorizon,
         showCompleted: Bool = true, hideUnavailable: Bool = false,
         showUnassignedRail: Bool = false, classification: PlanQuadrantRuleConfig = .init()) {
        self.parentTagID = parentTagID
        self.tagIDs = tagIDs
        self.groupMode = groupMode
        self.horizon = horizon
        self.showCompleted = showCompleted
        self.hideUnavailable = hideUnavailable
        self.showUnassignedRail = showUnassignedRail
        self.classification = classification
    }

    private enum CodingKeys: String, CodingKey {
        case parentTagID, tagIDs, groupMode, horizon, showCompleted, hideUnavailable, showUnassignedRail,
             classification
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        parentTagID = try container.decodeIfPresent(String.self, forKey: .parentTagID)
        tagIDs = try container.decodeIfPresent([PlanQuadrant: String].self, forKey: .tagIDs) ?? [:]
        groupMode = try container.decodeIfPresent(PlanQuadrantGroupMode.self, forKey: .groupMode) ?? .project
        horizon = try container.decodeIfPresent(PlanQuadrantHorizon.self, forKey: .horizon) ?? Self.legacyDecodedHorizon
        showCompleted = try container.decodeIfPresent(Bool.self, forKey: .showCompleted) ?? true
        hideUnavailable = try container.decodeIfPresent(Bool.self, forKey: .hideUnavailable) ?? false
        showUnassignedRail = try container.decodeIfPresent(Bool.self, forKey: .showUnassignedRail) ?? false
        classification = try container.decodeIfPresent(PlanQuadrantRuleConfig.self, forKey: .classification) ?? .init()
    }

    func validate() throws {
        var seen = Set<String>()
        if let parentTagID {
            guard TaskLinkPolicy.validID(parentTagID) else { throw PlanPolicy.invalid }
            seen.insert(parentTagID)
        }
        for id in tagIDs.values {
            guard TaskLinkPolicy.validID(id), seen.insert(id).inserted else { throw PlanPolicy.invalid }
        }
        try classification.validate()
    }

    func classify(_ tags: [PlanFacet]) -> (quadrant: PlanQuadrant?, conflict: Bool, parentOnly: Bool) {
        let ids = Set(tags.map(\.id))
        let matched = PlanQuadrant.allCases.filter { quadrant in
            tagIDs[quadrant].map(ids.contains) ?? false
        }
        if let first = matched.first {
            return (first, matched.count > 1, false)
        }
        return (nil, false, parentTagID.map(ids.contains) ?? false)
    }

    func rewritten(_ current: [String], target: PlanQuadrant?) throws -> [String]? {
        try validate()
        guard current.count <= PlanPolicy.maxTags, Set(current).count == current.count,
              current.allSatisfy(TaskLinkPolicy.validID) else { throw PlanPolicy.invalid }
        let targetID = try target.map { quadrant -> String in
            guard let id = tagIDs[quadrant] else { throw PlanPolicy.invalid }
            return id
        }
        var managed = Set(tagIDs.values)
        if let parentTagID { managed.insert(parentTagID) }
        let managedInCurrent = current.filter { managed.contains($0) }
        let unrelated = current.filter { !managed.contains($0) }
        let next = targetID.map { unrelated + [$0] } ?? unrelated
        guard next.count <= PlanPolicy.maxTags else { throw PlanPolicy.invalid }
        guard managedInCurrent != (targetID.map { [$0] } ?? []) else { return nil }
        return next
    }
}
