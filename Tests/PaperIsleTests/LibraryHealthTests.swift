import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LibraryHealthTests {
    private let now = Date(timeIntervalSinceReferenceDate: 780_000_000)

    private func shelf(_ documents: [Document], folders: [LibraryFolder] = [], mode: AccessMode = .local) -> Shelf {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = Library(id: UUID(), name: "项目", revision: UUID(), root: root, documents: documents, folders: folders)
        return Shelf(library: library, mode: mode)
    }

    @Test func storedTargetsSurviveRenamesAndCannotRebindByTitle() throws {
        let group = LibraryFolder(name: "研发")
        let first = Document(title: "新标题", body: "内容", modified: now, folderID: group.id, tags: ["规范"])
        let old = Document(title: "旧标题", body: "另一个目标", modified: now, folderID: group.id, tags: ["规范"])
        let removed = UUID()
        let duplicate = Document(title: "已移除", body: "刚刚新建", modified: now, folderID: group.id, tags: ["规范"])
        let source = Document(title: "概述", body: "[[旧标题]] [[已移除]] [[已移除]]",
                              modified: now, folderID: group.id, tags: ["概述"],
                              references: ["旧标题": first.id, "已移除": removed])
        let report = try LibraryHealthReport(shelf([first,old,duplicate,source], folders: [group]), now: now)
        #expect(report.initialGroup == .brokenLinks)
        #expect(report.rows[.brokenLinks]?.map(\.id) == [source.id])
        #expect(report.rows[.brokenLinks]?.first?.detail == "已移除")
        #expect(report.rows[.isolated]?.map(\.id) == [old.id,duplicate.id])
        #expect(report.rows[.unboundLinks] == nil)
        #expect(report.affectedCount == 3)
        let copy = try LibraryHealthReport(shelf([source], folders: [group], mode: .readOnly), now: now)
        #expect(copy.rows[.brokenLinks]?.first?.detail.contains("旧标题") == true)
        #expect(copy.rows[.isolated]?.first?.id == source.id)
    }

    @Test func ambiguityUsesNormalizedTitlesExcludesTheSourceAndIgnoresCode() throws {
        let source = Document(title: "自述", body: """
            ## [[API]]
            [[自述]] [[归档]] [[归档]] [[不存在]]
            \u{60}[[行内代码]]\u{60}
            ~~~swift
            [[示例]]
            ~~~
            \u{60}\u{60}\u{60}md
            [[跳过]]
            \u{60}\u{60}\u{60}
            """)
        let api = Document(title: "api", body: "规范")
        let other = Document(title: "API", body: "规范")
        let similar = Document(title: "自述", body: "其他")
        let unique = Document(title: "归档", body: "记录")
        let report = try LibraryHealthReport(shelf([source,api,other,similar,unique]))
        #expect(report.rows[.ambiguousLinks]?.map(\.id) == [source.id])
        #expect(report.rows[.ambiguousLinks]?.first?.detail == "API")
        let names = try #require(report.rows[.unboundLinks]?.first?.detail)
        #expect(Set(names.components(separatedBy: "、")) == Set(["不存在", "自述", "归档"]))
        #expect(report.rows[.isolated]?.count == 5)
        #expect(report.affectedCount == 5)
    }

    @Test func overlapDoesNotInflateDocumentTotalsOrIncludeDirectories() throws {
        let branch = LibraryFolder(name: "建设")
        let child = LibraryFolder(name: "空目录", parentID: branch.id)
        let populated = LibraryFolder(name: "上线")
        let image = Source(name: "现场.png", digest: "image", segments: [])
        let text = Source(name: "说明.md", digest: "text", segments: [Segment(locator: "起点", text: "说明")])
        let attached = Document(title: "现场", body: "", modified: now, sources: [text,image])
        let note = Document(title: "方案", body: "说明", modified: now, folderID: populated.id, tags: ["技术"])
        let report = try LibraryHealthReport(shelf([attached,note], folders: [branch,child,populated]), now: now)
        #expect(report.rows[.emptyFolders]?.map(\.id) == [child.id])
        #expect(report.rows[.noText]?.map(\.id) == [attached.id])
        #expect(report.rows[.noText]?.first?.detail == image.name)
        #expect(report.rows[.unfiled]?.map(\.id) == [attached.id])
        #expect(report.rows[.untagged]?.map(\.id) == [attached.id])
        #expect(report.affectedCount == 2)
        let empty = try LibraryHealthReport(shelf([]))
        #expect(empty.rows.isEmpty)
        #expect(empty.affectedCount == 0)
    }

    @Test func staleUsesTheSameCalendarBoundaryAsSmartFolders() throws {
        let boundary = try #require(Calendar.current.date(byAdding: .day, value: -90, to: now))
        let exact = Document(title: "边界", body: "正文", modified: boundary)
        let older = Document(title: "较早", body: "正文", modified: boundary.addingTimeInterval(-1))
        let earliest = Document(title: "最早", body: "正文", modified: boundary.addingTimeInterval(-2))
        let report = try LibraryHealthReport(shelf([exact,older,earliest]), now: now)
        #expect(report.rows[.stale]?.map(\.id) == [earliest.id,older.id])
    }

    @Test func staleReadOnlyOrUnrelatedSelectionsCannotWrite() throws {
        let a = Document(title: "甲", body: "正文")
        let b = Document(title: "乙", body: "正文", tags: ["待查"])
        let original = shelf([a,b])
        let report = try LibraryHealthReport(original)
        try report.validate([a.id,b.id], group: .unfiled, in: original, writing: true)
        #expect(throws: Problem.self) { try report.validate([b.id], group: .untagged, in: original, writing: true) }
        #expect(throws: Problem.self) { try report.validate([], group: .untagged, in: original) }
        #expect(throws: Problem.self) { try report.validate([a.id], group: .unfiled, in: nil) }
        let shared = Shelf(library: original.library, mode: .readOnly)
        #expect(!report.matches(shared))
        let readReport = try LibraryHealthReport(shared)
        try readReport.validate([a.id], group: .unfiled, in: shared)
        #expect(throws: Problem.self) { try readReport.validate([a.id], group: .unfiled, in: shared, writing: true) }
        let another = shelf([a,b])
        #expect(!report.matches(another))
        for revision in [original.library.revision, UUID()] {
            let changed = Library(id: original.id, name: original.library.name, revision: revision,
                                  root: original.library.root, documents: [a])
            let newer = Shelf(library: changed, mode: original.mode)
            #expect(throws: Problem.self) { try report.validate([a.id], group: .untagged, in: newer, writing: true) }
        }
    }

    @Test func veryDeepPathsStayIterativeAndOnlyEmptyLeavesAreListed() throws {
        var chain = [LibraryFolder]()
        for n in 0..<2_048 { chain.append(LibraryFolder(name: String(n), parentID: chain.last?.id)) }
        let report = try LibraryHealthReport(shelf([], folders: chain.reversed()))
        #expect(report.rows[.emptyFolders]?.count == 1)
        #expect(report.rows[.emptyFolders]?.first?.id == chain.last?.id)
        #expect(report.affectedCount == 0)
    }

    @Test func titleSearchStaysWithinCategoryAndRejectsMalformedQueries() throws {
        let a = Document(title: "API 说明", body: "正文")
        let b = Document(title: "api 变更", body: "正文", tags: ["待查"])
        let folder = LibraryFolder(name: "API")
        let report = try LibraryHealthReport(shelf([a,b], folders: [folder]))
        #expect(try report.filteredRows(.untagged, query: " api ").map(\.id) == [a.id])
        #expect(try report.filteredRows(.emptyFolders, query: "api").map(\.id) == [folder.id])
        #expect(try report.filteredRows(.unfiled, query: "").count == 2)
        #expect(try report.filteredRows(.unfiled, query: "正文").isEmpty)
        for invalid in ["api\n", "\t", String(repeating: "词", count: Policy.maxQuery + 1)] {
            #expect(throws: Problem.self) { _ = try report.filteredRows(.unfiled, query: invalid) }
        }
    }

    @Test func invalidSnapshotsFailBeforeAnyActions() {
        let note = Document(title: "说明", body: "文字")
        let first = UUID(), second = UUID()
        let f = LibraryFolder(id: first, name: "甲", parentID: second)
        let g = LibraryFolder(id: second, name: "乙", parentID: first)
        let missing = Document(title: "目录缺失", body: "正文", folderID: first)
        let tooLong = Document(title: "超限", body: String(repeating: "甲", count: Policy.maxNote + 1))
        let selfReference = Document(id: first, title: "自引用", body: "[[自引用]]", references: ["自引用": first])
        for item in [shelf([note,note]), shelf([missing]), shelf([tooLong]), shelf([selfReference]),
                     shelf([],folders:[f,g]), shelf([],folders:[f]), shelf([Document(title: "", body: "正文")]),
                     shelf(Array(repeating: note, count: Policy.maxTopics + 1))] {
            #expect(throws: Problem.self) { _ = try LibraryHealthReport(item) }
        }
    }

    @Test func cancelledScanNeverPublishesPartialCounts() async {
        let item = shelf([])
        let work = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try LibraryHealthReport(item)
        }
        await #expect(throws: CancellationError.self) { _ = try await work.value }
    }
}
