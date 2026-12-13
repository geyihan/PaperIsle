import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LinkRepairTests {
    private func entry(_ doc: Document, _ others: [Document], folders: [LibraryFolder] = [],
                       mode: AccessMode = .local) -> Entry {
        let library = Library(id: UUID(), name: "手册", revision: UUID(), root: URL(fileURLWithPath: "/"),
                              documents: [doc] + others, folders: folders)
        return Entry(library: library, mode: mode, doc: doc)
    }

    @Test func sameTitleCandidatesUseIdentityAndLocation() throws {
        let folder = LibraryFolder(name: "受理")
        let firstID = try #require(UUID(uuidString: "01234567-1111-4444-8888-000000000001"))
        let secondID = try #require(UUID(uuidString: "01234567-1111-4444-8888-000000000002"))
        let a = Document(id: firstID, title: "流程", body: "甲", folderID: folder.id)
        let b = Document(id: secondID, title: "流程", body: "乙", tags: ["交付"])
        let other = Document(title: "草案", body: "丙")
        let source = Document(title: "总览", body: "[[流程]]\n[[草案]]\n[[流程]]", references: ["草案": other.id])
        let catalog = try LinkRepairDirectory(entry: entry(source, [a, b, other], folders: [folder]),
                                              mode: .repair(label: nil))
        #expect(catalog.initialLabel == "流程")
        let result = try catalog.candidates(query: "", label: catalog.initialLabel)
        #expect(result.count == 3)
        #expect(result.last?.id == other.id)
        #expect(try catalog.candidates(query: "受理", label: "").first?.identifier == firstID.uuidString)
        #expect(try catalog.candidates(query: "交付", label: "").first?.identifier == secondID.uuidString)
        #expect(try catalog.candidates(query: secondID.uuidString, label: "").map(\.id) == [b.id])
        let change = try catalog.proposal(for: b.id, label: "流程")
        #expect(change.preview.occurrences == 2)
        #expect(change.preview.document.references == ["流程": b.id, "草案": other.id])
        #expect(change.preview.document.body == source.body)
        let redirected = try catalog.proposal(for: a.id, label: "草案")
        #expect(redirected.preview.priorID == other.id)
        #expect(redirected.preview.targetID == a.id)
    }

    @Test func connectingReusesOriginalLabelAndNeverRedirectsAnOccupiedLabel() throws {
        let target = Document(title: "QA", body: "流程")
        let old = Document(title: "旧 QA", body: "旧流程")
        let used = Document(title: "入口", body: "[[QA]]", references: ["QA": old.id])
        let free = Document(title: "备注", body: "[[qa]] 及 [[qa]]")
        let ambiguous = Document(title: "多处", body: "[[qa]] 或 [[Qa]]")
        let catalog = try LinkRepairDirectory(entry: entry(target, [old, used, free, ambiguous]), mode: .connect)
        #expect(catalog.initialLabel == target.title)
        let existing = try catalog.proposal(for: free.id, label: target.title)
        #expect(existing.source.id.document == free.id)
        #expect(existing.preview.label == "qa")
        #expect(existing.preview.occurrences == 2)
        #expect(!existing.preview.appended)
        #expect(throws: Problem.self) { try catalog.proposal(for: used.id, label: target.title) }
        #expect(throws: Problem.self) { try catalog.proposal(for: ambiguous.id, label: target.title) }
        #expect(try catalog.proposal(for: ambiguous.id, label: "Qa").preview.label == "Qa")
        let addition = try catalog.proposal(for: used.id, label: "验收")
        #expect(addition.preview.appended)
        #expect(addition.preview.document.body == "[[QA]]\n\n[[验收]]")
        #expect(addition.preview.document.references == ["QA": old.id, "验收": target.id])
    }

    @Test func inputsAndRevisionsAreCheckedBeforePreview() throws {
        let doc = Document(title: "入口", body: "[[新文档]]")
        let other = Document(title: "新文档", body: "资料")
        let anchor = entry(doc, [other])
        let catalog = try LinkRepairDirectory(entry: anchor, mode: .connect)
        #expect(catalog.matches(Shelf(library: anchor.library, mode: .local)))
        #expect(!catalog.matches(nil))
        #expect(!catalog.matches(Shelf(library: anchor.library, mode: .readOnly)))
        #expect(!catalog.matches(Shelf(library: entry(doc, [other]).library, mode: .local)))
        for query in ["无效\r\n", "\u{0000}", String(repeating: "a", count: Policy.maxQuery + 1),
                      String(repeating: "a\u{301}\u{301}", count: Policy.maxQuery)] {
            #expect(throws: Problem.self) { try catalog.candidates(query: query, label: "") }
        }
        for label in ["", " ", "a\nb", "[[a]]", "a ", String(repeating: "a", count: Policy.maxName + 1)] {
            #expect(throws: Problem.self) { try catalog.proposal(for: other.id, label: label) }
        }
        for id in [doc.id, UUID()] {
            #expect(throws: Problem.self) { try catalog.proposal(for: id, label: "邻居") }
        }
        #expect(throws: Problem.self) { try LinkRepairDirectory(entry: anchor, mode: .repair(label: "不存在")) }
        #expect(throws: Problem.self) { try LinkRepairDirectory(entry: entry(doc, [doc]), mode: .connect) }
        let readOnly = try LinkRepairDirectory(entry: entry(doc, [other], mode: .readOnly), mode: .connect)
        #expect(throws: Problem.self) { try readOnly.proposal(for: other.id, label: "入口") }
    }

    @Test func deepFoldersAreBoundedAndCodeSamplesCannotBeChosen() throws {
        var folders = [LibraryFolder]()
        for n in 0..<1200 { folders.append(LibraryFolder(name: "目录\(n)", parentID: folders.last?.id)) }
        let doc = Document(title: "入口", body: "~~~\n[[目标]]\n~~~")
        let other = Document(title: "目标", body: "正文", folderID: folders.last?.id)
        let fixed = entry(doc, [other], folders: folders)
        #expect(throws: Problem.self) { try LinkRepairDirectory(entry: fixed, mode: .repair(label: nil)) }
        let catalog = try LinkRepairDirectory(entry: fixed, mode: .connect)
        let row = try #require(catalog.candidates(query: "目录1199", label: "").first)
        #expect(row.path.hasPrefix("…"))
        #expect(!row.path.contains("目录0"))
    }
}
