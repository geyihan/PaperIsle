import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("本机报告模板")
struct ReportLayoutTests {
    @Test func sectionsAreStructuredAndBoundToAudience() throws {
        let template = ReportLayout(name: "试用", title: "月度核对", audience: .team, blocks: [
            .init(field: .results, heading: "先看成果"),
            .init(field: .summary, heading: "后看总结", note: "[固定说明](file:///hidden)")
        ])
        var writer = PlanReport.Writer(layout: template)
        try writer.append("不显示的统计")
        writer.begin(.summary)
        try writer.append("我的总结")
        writer.begin(.results)
        try writer.append("本月成果")
        let report = try writer.finish(title: "默认")
        let first = try #require(report.body.range(of: "本月成果"))
        let last = try #require(report.body.range(of: "我的总结"))
        #expect(first.upperBound < last.lowerBound)
        #expect(!report.body.contains("不显示的统计"))
        #expect(!report.body.contains("[固定说明](file:///hidden)"))
        var wrong = PlanReport.Writer(layout: template, audience: .external)
        wrong.begin(.summary)
        try wrong.append("保密")
        #expect(throws: (any Error).self) { try wrong.finish(title: "报告") }
    }

    @Test func titleIsLiteralInMetadataAndEscapedExactlyOnceInMarkdown() throws {
        for title in ["研发 & 运维", "[资料](file:///hidden)", String(repeating: "&", count: Policy.maxName)] {
            let layout = ReportLayout(name: "标题", title: title, audience: .team,
                                      blocks: [.init(field: .summary, heading: "正文")])
            try layout.validate()
            var writer = PlanReport.Writer(layout: layout)
            writer.begin(.summary)
            try writer.append("内容")
            let report = try writer.finish(title: "默认")
            #expect(report.title == title && report.filename == title)
            #expect(try report.draft().title == title)
            #expect(report.markdown.hasPrefix(PlanReport.Format.heading + ClippingMarkdown.literal(title)
                                              + PlanReport.Format.paragraph))
        }
    }

    @Test func templatesAndConcurrentEdits() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = ReportLayoutStore(home: home)
        #expect(ReportLayout.presets.count == 6)
        for layout in ReportLayout.presets { try layout.validate() }
        var copy = try #require(ReportLayout.presets.first { $0.audience == .external })
        #expect(throws: (any Error).self) { try store.write([copy], replacing: []) }
        copy.id = UUID()
        copy.name = "自定义"
        try store.write([copy], replacing: [])
        #expect(throws: (any Error).self) { try store.write([], replacing: []) }
        #expect(try store.read() == [copy])
        var invalid = copy
        invalid.blocks.append(.init(field: .overview, heading: "未授权统计"))
        #expect(throws: (any Error).self) { try invalid.validate() }
        invalid = copy
        invalid.blocks += copy.blocks
        #expect(throws: (any Error).self) { try invalid.validate() }
        try store.write([], replacing: [copy])
        #expect(try store.read().isEmpty)
        let path = try #require(FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil).first)
        let bad = Data([1, 2])
        try bad.write(to: path)
        #expect(throws: (any Error).self) { try store.write([], replacing: []) }
        #expect(try Data(contentsOf: path) == bad)
    }
}
