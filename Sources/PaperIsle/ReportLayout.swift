import Foundation
import IsleCore

/// A frozen copy belongs to the revision, never to its access scope.
struct ReportLayout: Codable, Equatable, Sendable, Identifiable {
    enum Field: String, Codable, CaseIterable, Sendable {
        case overview, summary, results, overdue, next, materials, trend, moves, notes
        var external: Bool { self == .summary || self == .results || self == .materials }
    }

    struct Block: Codable, Equatable, Sendable {
        var field: Field
        var heading: String
        var note = ""
    }
    var id = UUID()
    var revision = UUID()
    var name: String
    var title: String
    var audience: DeliveryDraft.Audience
    var blocks: [Block]

    func contains(_ field: Field) -> Bool { blocks.contains { $0.field == field } }

    // Built-in templates have fresh runtime IDs after relaunch. Compare the
    // complete frozen definition so an updated preset cannot silently replace it.
    func matchesPreset(_ preset: Self) -> Bool {
        name == preset.name && title == preset.title && audience == preset.audience && blocks == preset.blocks
    }

    enum Labels {
        static let name = "模板名称", title = "报告标题", heading = "章节标题", note = "固定说明"
        static let summary = "报告总结"
        static let invalid = Problem("请检查模板章节、受众和标题。")
    }
    func validate() throws {
        try PlanPolicy.check(name, Labels.name, limit: PlanPolicy.maxFacet)
        try PlanPolicy.check(title, Labels.title, limit: Policy.maxName)
        guard !blocks.isEmpty, blocks.count <= Field.allCases.count,
              Set(blocks.map(\.field)).count == blocks.count else { throw Labels.invalid }
        for block in blocks {
            guard audience == .team || block.field.external else { throw Labels.invalid }
            try PlanPolicy.check(block.heading, Labels.heading, limit: PlanPolicy.maxFacet)
            try PlanPolicy.check(block.note, Labels.note, limit: PlanPolicy.maxNote, lines: true, empty: true)
        }
    }
}

struct PeriodDraft: Codable, Equatable, Sendable {
    var summary = ""
    var highlights: Set<UUID>?
    var includeNext = false
    var includeOverdue: Bool?
    var includeTrend = false
    var includeMoves = false
    var includeNotes = false

    func validate(for kind: ReportContext.Kind) throws {
        try PlanPolicy.check(summary, ReportLayout.Labels.summary, limit: PlanPolicy.maxNote, lines: true, empty: true)
        guard (highlights?.count ?? .zero) <= PlanPolicy.maxItems, kind.periodUnit != nil,
              kind == .retrospective ? !includeTrend : (!includeMoves && !includeNotes) else {
            throw ReportPolicy.invalid
        }
    }
}

extension ReportContext.Kind {
    var periodUnit: ReportPeriod.Unit? {
        switch self {
        case .month: .month
        case .quarter: .quarter
        case .retrospective: .week
        default: nil
        }
    }
}
