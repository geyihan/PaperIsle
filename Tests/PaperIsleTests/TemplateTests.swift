import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TemplateTests {
    private func newHome() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func builtinsRenderWithoutChangingEditorBodyCompatibility() throws {
        let date = Date(timeIntervalSince1970: 0)
        let zone = try #require(TimeZone(secondsFromGMT: 8 * 3600))
        for type in DocumentTemplate.allCases {
            let template = TemplatePattern.preset(type)
            let doc = try template.applying(to: Document(title: "", body: ""), at: date, zone: zone)
            #expect(doc.title == type.rawValue + " 1970-01-01")
            #expect(doc.body == type.body)
            #expect(doc.attributes.isEmpty && doc.tags.isEmpty)
        }
        let value = TemplatePattern(name: "周报", title: "{{日期}} {{时间}}",
                                    body: "{{时间}} · {{日期}} · {{未知}}", tags: ["{{日期}}"],
                                    attributes: ["日期": "{{日期}}"])
        let expanded = try value.expanded(at: date, zone: zone)
        #expect(expanded.title == "1970-01-01 08:00")
        #expect(expanded.body == "08:00 · 1970-01-01 · {{未知}}")
        #expect(expanded.attributes == value.attributes)
        #expect(expanded.tags == value.tags)
        #expect(throws: Problem.self) { _ = try value.expanded(at: .distantFuture) }
    }

    @Test func templateSearchNeverSelectsHiddenOrInvalidItems() {
        let custom = PersonalTemplate(id: UUID(), pattern: .init(name: "SRE 周报", body: "内容"))
        let filtered = TemplateCatalogue(query: "sre", items: [custom], preferred: .preset(.delivery))
        #expect(filtered.valid && filtered.presets.isEmpty)
        #expect(filtered.choice == .personal(custom.id))
        #expect(filtered.selected == custom.pattern)
        let restored = TemplateCatalogue(query: "交付", items: [custom], preferred: .personal(custom.id))
        #expect(restored.selected == TemplatePattern.preset(.delivery))
        let missing = TemplateCatalogue(query: "未收录", items: [custom], preferred: .personal(custom.id))
        #expect(missing.valid && missing.selected == nil && missing.choice == nil)
        for query in ["\n", String(repeating: "a", count: Policy.maxQuery + 1),
                      String(repeating: "\u{301}", count: TemplatePolicy.maxQueryBytes)] {
            let invalid = TemplateCatalogue(query: query, items: [custom], preferred: .personal(custom.id))
            #expect(!invalid.valid && invalid.selected == nil)
        }
    }

    @Test func documentCopyCarriesOnlyReusableFields() throws {
        let source = Source(name: "机密原件.md", digest: "sensitive-digest", segments: [Segment(locator: "行", text: "专属附件内容")])
        let doc = Document(title: "新人资料", body: "## 要点\n\n[[目标]]", sources: [source], folderID: UUID(),
                           tags: ["培训"], attributes: ["作者":"张三"], references: ["目标":UUID()], position: 3)
        let value = TemplatePattern.copying(doc)
        #expect(value.title.isEmpty && value.name == doc.title)
        #expect(value.body == doc.body && value.tags == doc.tags && value.attributes == doc.attributes)
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        #expect(!json.contains(doc.id.uuidString))
        #expect(!json.contains(source.name))
        #expect(!json.contains(source.digest))
        #expect(!json.contains(source.segments[0].text))
        let material = try value.applying(to: Document(title: "", body: ""))
        #expect(material.sources.isEmpty && material.references.isEmpty && material.folderID == nil && material.position == nil)
        #expect(material.id != doc.id)
        #expect(throws: Problem.self) { try TemplatePattern.copying(Document(title: "仅附件", body: "", sources: [source])).validate() }
    }

    @Test func editorMergePreservesExistingValuesAndIdentity() throws {
        let source = Source(name: "原件.txt", digest: "content", segments: [])
        let original = Document(title: "已有标题", body: "原样保留\n\n", sources: [source], folderID: UUID(),
                                tags: ["Api", "交付"], attributes: ["Project":"已有", "版本":"第一版"],
                                references: ["手册":UUID()], position: 2)
        let value = TemplatePattern(name: "复盘", title: "默认标题", body: "## 原因", tags: ["API", "上线"],
                                    attributes: ["project":"不替换", "状态":"草案"])
        var expected = original
        expected.body += value.body
        expected.tags.append("上线")
        expected.attributes["状态"] = "草案"
        #expect(try value.applying(to: original) == expected)
        #expect(try value.applying(to: Document(title: "", body: "")).title == "默认标题")
        let fullTags = (0..<Policy.maxTags).map { "标签\($0)" }
        let fullFields = Dictionary(uniqueKeysWithValues: (0..<Policy.maxAttributes).map { ("属性\($0)", "值") })
        for doc in [Document(title: "", body: "", tags: fullTags), Document(title: "", body: "", attributes: fullFields),
                    Document(title: "", body: String(repeating: "词", count: Policy.maxNote))] {
            #expect(throws: Problem.self) { _ = try value.applying(to: doc) }
        }
    }

    @Test func validatesRawFieldsAndExpandedLimitsBeforeWriting() throws {
        let invalid = [
            TemplatePattern(name: "  ", body: "内容"),
            TemplatePattern(name: "含\n换行", body: "内容"),
            TemplatePattern(name: "过长", title: String(repeating: "a", count: Policy.maxName + 1), body: "正文"),
            TemplatePattern(name: "日期标题", title: String(repeating: "甲", count: Policy.maxName - TemplatePolicy.date.count) + TemplatePolicy.date, body: "正文"),
            TemplatePattern(name: "日期正文", body: String(repeating: "甲", count: Policy.maxNote - TemplatePolicy.date.count) + TemplatePolicy.date),
            TemplatePattern(name: "控制字符", body: "a\u{00}b"),
            TemplatePattern(name: "重复", body: "正文", tags: ["CPU","cpu"]),
            TemplatePattern(name: "属性重复", body: "正文", attributes: ["ID":"甲","id":"乙"]),
            TemplatePattern(name: "属性值为空", body: "正文", attributes: ["类型":""])
        ]
        for value in invalid {
            #expect(throws: Problem.self) { _ = try value.expanded() }
        }
    }

    @Test func privateStoreRoundTripUpdateDeleteAndConflictingSnapshots() throws {
        let home = try newHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: TemplatePolicy.file)
        let first = try TemplateStore.load(home: home)
        #expect(first.items.isEmpty && !FileManager.default.fileExists(atPath: file.path))
        let value = TemplatePattern(name: "SRE", title: "交接 {{日期}}", body: "## 项目", tags: ["交接"], attributes: ["属性":"值"])
        let saved = try first.saving(value)
        let prior = try #require(saved.items.first)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == Desktop.privateFileMode)
        #expect(try TemplateStore.load(home: home).items == [prior])
        #expect(throws: Problem.self) { _ = try first.saving(value) }
        #expect(throws: Problem.self) { _ = try saved.saving(.init(name: "sre", body: "重复")) }
        #expect(throws: Problem.self) { _ = try saved.saving(.preset(.meeting)) }
        #expect(throws: Problem.self) { _ = try saved.saving(value, replacing: UUID()) }
        #expect(throws: Problem.self) { _ = try saved.removing(UUID()) }
        var renamed = value
        renamed.name = "值班交接"
        let updated = try saved.saving(renamed, replacing: prior.id)
        #expect(updated.items.first?.id == prior.id && updated.items.first?.pattern == renamed)
        #expect(throws: Problem.self) { _ = try saved.removing(prior.id) }
        #expect(try TemplateStore.load(home: home).items == updated.items)
        let emptied = try updated.removing(prior.id)
        #expect(emptied.items.isEmpty)
        #expect(try TemplateStore.load(home: home).items.isEmpty)
    }

    @Test func malformedArchiveIsNeverSilentlyReplaced() throws {
        let home = try newHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: TemplatePolicy.file)
        let empty = try TemplateStore.load(home: home)
        let good = TemplatePattern(name: "案例", body: "原故障")
        let record = PersonalTemplate(id: UUID(), pattern: good)
        struct TestArchive: Encodable {
            let schema: Int
            let items: [PersonalTemplate]
        }
        let invalid = [
            TestArchive(schema: TemplatePolicy.schema + 1, items: []),
            TestArchive(schema: TemplatePolicy.schema, items: [record,record]),
            TestArchive(schema: TemplatePolicy.schema, items: [record, .init(id: UUID(), pattern: good)]),
            TestArchive(schema: TemplatePolicy.schema, items: [.init(id: UUID(), pattern: .init(name: "", body: "案例"))]),
            TestArchive(schema: TemplatePolicy.schema, items: (0...TemplatePolicy.maxItems).map { .init(id: UUID(), pattern: .init(name: String($0), body: "复盘")) })
        ]
        let cases = try invalid.map { try JSONEncoder().encode($0) } + [Data(), Data("not json".utf8), Data(count: TemplatePolicy.maxBytes + 1)]
        for bytes in cases {
            try bytes.write(to: file)
            #expect(throws: Problem.self) { _ = try TemplateStore.load(home: home) }
            #expect(throws: Problem.self) { _ = try empty.saving(good) }
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func linksAndBusyDirectoryCausePreservingFailures() throws {
        let home = try newHome()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let snapshot = try TemplateStore.load(home: home)
        let value = TemplatePattern(name: "交接", body: "正文")
        let output = home.appending(path: TemplatePolicy.file)
        let external = home.appending(path: "outside")
        let bytes = Data("preserve".utf8)
        try bytes.write(to: external)
        try manager.createSymbolicLink(at: output, withDestinationURL: external)
        #expect(throws: Problem.self) { _ = try TemplateStore.load(home: home) }
        #expect(throws: Problem.self) { _ = try snapshot.saving(value) }
        try manager.removeItem(at: output)
        try manager.linkItem(at: external, to: output)
        #expect(throws: Problem.self) { _ = try TemplateStore.load(home: home) }
        #expect(throws: Problem.self) { _ = try snapshot.saving(value) }
        #expect(try Data(contentsOf: external) == bytes)
        try manager.removeItem(at: output)
        let linkedHome = home.appending(path: "linked-home")
        try manager.createSymbolicLink(at: linkedHome, withDestinationURL: home)
        #expect(throws: Problem.self) { _ = try TemplateStore.load(home: linkedHome) }
        let descriptor = open(home.path, O_DIRECTORY | O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: Problem.self) { _ = try snapshot.saving(value) }
        #expect(!manager.fileExists(atPath: output.path))
    }
}
