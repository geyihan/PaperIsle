import Foundation
import IsleCore
import OSLog

extension ReportLayout.Field {
    var label: String {
        switch self {
        case .overview: "概况"
        case .summary: "工作总结"
        case .results: "成果明细"
        case .overdue: "延期与遗留"
        case .next: "后续安排"
        case .materials: "交付资料"
        case .trend: "趋势对比"
        case .moves: "改期分析"
        case .notes: "复盘记录"
        }
    }
}

extension ReportLayout {
    static let presets: [ReportLayout] = [
        preset("管理层汇报", [.overview, .summary, .results, .overdue, .next]),
        preset("客户进展", [.summary, .results, .materials], audience: .external),
        preset("个人复盘", [.summary, .overview, .results, .moves, .overdue, .notes, .next]),
        preset("项目交付", [.overview, .results, .materials, .summary]),
        preset("月度总结", [.overview, .results, .summary, .trend, .overdue, .next]),
        preset("季度总结", [.overview, .trend, .summary, .results, .overdue, .next])
    ]

    private static func preset(_ name: String, _ fields: [Field], audience: DeliveryDraft.Audience = .team) -> Self {
        Self(name: name, title: name, audience: audience, blocks: fields.map { Block(field: $0, heading: $0.label) })
    }
}

struct ReportLayoutStore: Sendable {
    private enum Rules: LocalArchivePolicy {
        static let file = "report-templates.json"
        static let maxBytes = Policy.mebibyte, count = 64, schema = 1
        static let unavailable = Problem("模板无法安全读写，请检查存储或模板格式。原文件已保留。")
        static let stale = Problem("另一窗口已修改模板，请重新打开模板管理。")
        static let duplicate = Problem("模板名称重复或数量超过上限。")
    }
    private struct Catalog: Codable {
        let schema: Int
        let layouts: [ReportLayout]
    }
    private typealias File = LocalArchiveFile<Rules>
    let home: URL

    private func validate(_ layouts: [ReportLayout]) throws {
        guard layouts.count <= Rules.count else { throw Rules.duplicate }
        var ids = Set(ReportLayout.presets.map(\.id))
        var names = Set(ReportLayout.presets.map { Organization.key($0.name) })
        for layout in layouts {
            try layout.validate()
            guard ids.insert(layout.id).inserted, names.insert(Organization.key(layout.name)).inserted else {
                throw Rules.duplicate
            }
        }
    }

    private func decode(_ data: Data?) throws -> [ReportLayout] {
        guard let data else { return [] }
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
              catalog.schema == Rules.schema else { throw Rules.unavailable }
        try validate(catalog.layouts)
        return catalog.layouts
    }

    func read() throws -> [ReportLayout] { try decode(File(home: home).read()) }

    func write(_ layouts: [ReportLayout], replacing expected: [ReportLayout]) throws {
        try validate(layouts)
        let data = try JSONEncoder().encode(Catalog(schema: Rules.schema, layouts: layouts))
        guard data.count <= Rules.maxBytes else { throw Rules.unavailable }
        let file = try File(home: home)
        try file.exclusively {
            let bytes = try file.read()
            guard try decode(bytes) == expected else { throw Rules.stale }
            try file.replaceLocked(data, replacing: bytes)
        }
        ReportPolicy.log.info("Updated local report templates, count=\(layouts.count, privacy: .public)")
    }
}
