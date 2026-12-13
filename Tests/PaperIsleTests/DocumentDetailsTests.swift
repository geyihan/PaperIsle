import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct DocumentDetailsTests {
    private func library(_ docs: [Document]) -> Library {
        Library(id: UUID(), name: "示例", revision: UUID(), root: FileManager.default.temporaryDirectory, documents: docs)
    }

    @Test func attributesRoundTripAndProtectIncompleteDrafts() throws {
        let fields = ["自定义": "运维组", DocumentField.version.rawValue: "1.4", DocumentField.type.rawValue: "上线清单"]
        var rows = AttributeDraft.rows(fields)
        #expect(rows.map(\.name) == ["类型", "版本", "自定义"])
        #expect(try AttributeDraft.fields(rows) == fields)
        #expect(!AttributeDraft.changed(rows, from: fields))
        rows.append(.init(name: "作者", value: ""))
        #expect(AttributeDraft.changed(rows, from: fields))
        #expect(AttributeDraft.issue(rows) != nil)
        rows.removeLast()
        rows.removeFirst()
        #expect(AttributeDraft.changed(rows, from: fields))
        #expect(AttributeDraft.issue(rows) == nil)
    }

    @Test func draftRejectsDuplicateInvalidAndOversizedFields() throws {
        let original = AttributeDraft(name: "API", value: "服务")
        let oversized = String(repeating: "\u{301}", count: Policy.maxAttributeValue * MemoryLayout<Unicode.Scalar>.size)
        let invalid = [
            original, .init(name: "api", value: "另一个"), .init(name: "", value: "值"),
            .init(name: " 名称", value: "值"), .init(name: "名称", value: "值\n另一个"),
            .init(name: String(repeating: "名", count: Policy.maxAttributeName + 1), value: "值"),
            .init(name: "名称", value: String(repeating: "值", count: Policy.maxAttributeValue + 1)),
            .init(name: "名称", value: oversized)
        ]
        for item in invalid {
            #expect(throws: Problem.self) { try AttributeDraft.fields([original, item]) }
        }
        let full = (0..<Policy.maxAttributes).map { AttributeDraft(name: "项\($0)", value: "值") }
        #expect(try AttributeDraft.fields(full).count == Policy.maxAttributes)
        #expect(throws: Problem.self) { try AttributeDraft.fields(full + [original]) }
    }

    @Test func templatesAppendOnlyBodyAndPreserveExistingText() throws {
        let original = Document(title: "笔记", body: "  原内容  \n")
        let example = Document(title: "会议", body: "## 会议结论", tags: ["不带出"], attributes: ["作者": "负责人"])
        let empty = Document(title: "附件", body: "")
        let shelf = library([original, example, empty])
        for template in DocumentTemplate.allCases {
            let result = try DocumentAddition.template(template).appending(to: original.body, from: original, in: shelf)
            #expect(result.hasPrefix(original.body))
            #expect(result.hasSuffix(template.body))
            #expect(result.contains("## "))
        }
        let reuse = DocumentAddition.reuse(example.id)
        #expect(try reuse.appending(to: "", from: original, in: shelf) == example.body)
        #expect(try reuse.appending(to: "前文\n\n", from: original, in: shelf) == "前文\n\n## 会议结论")
        let full = String(repeating: "文", count: Policy.maxNote)
        #expect(throws: Problem.self) { try reuse.appending(to: full, from: original, in: shelf) }
        for id in [original.id, empty.id, UUID()] {
            #expect(throws: Problem.self) { try DocumentAddition.reuse(id).appending(to: "", from: original, in: shelf) }
        }
    }

    @Test func linkPickerPreventsAmbiguousAndStaleTargets() throws {
        var original = Document(title: "笔记", body: "")
        let other = Document(title: "项目 A", body: "正文")
        let duplicate = Document(title: "项目 a", body: "同名")
        let unsupported = Document(title: "[标题]", body: "正文")
        let shelf = library([original, other, unsupported])
        let choice = DocumentAddition.link(other.id)
        #expect(try choice.appending(to: "详情", from: original, in: shelf) == "详情\n\n[[项目 A]]")
        for id in [original.id, unsupported.id, UUID()] {
            #expect(throws: Problem.self) { try DocumentAddition.link(id).appending(to: "", from: original, in: shelf) }
        }
        let collision = library([original, other, duplicate])
        #expect(throws: Problem.self) { try choice.appending(to: "", from: original, in: collision) }
        original.references = [other.title: UUID()]
        #expect(throws: Problem.self) { try choice.appending(to: "", from: original, in: shelf) }
    }
}
