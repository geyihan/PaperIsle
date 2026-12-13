import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LibraryHomeTests {
    private let now = Date(timeIntervalSinceReferenceDate: 700_000_000)

    private func shelf(_ documents: [Document], folders: [LibraryFolder] = [],
                       mode: AccessMode = .local, name: String = "资料") -> Shelf {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = Library(id: UUID(), name: name, revision: UUID(), root: root, documents: documents, folders: folders)
        return Shelf(library: library, mode: mode)
    }

    private func key(_ shelf: Shelf, _ doc: Document) -> EntryKey {
        .init(library: shelf.id, document: doc.id)
    }

    private func visit(_ shelf: Shelf, _ doc: Document, secondsAgo: TimeInterval = 0, count: Int = 1) -> RecentVisit {
        RecentVisit(key: key(shelf, doc), date: now.addingTimeInterval(-secondsAgo), count: count)
    }

    @Test func sampleGuideKeepsAllLessonsInLibraryOrderRegardlessOfVisits() {
        let first = LibraryFolder(name: "阅读")
        let second = LibraryFolder(name: "整理")
        let documents = (0...BrowserLayout.homeLinks).map {
            Document(title: "练习 \($0)", body: "摘要\n\n下一段", folderID: first.id)
        }
        let last = Document(title: "标签", body: "归类", folderID: second.id)
        let example = shelf([last] + documents, folders: [first, second], mode: .example)
        let data = LibraryHomeData(shelf: example, visits: [visit(example, last)], pins: [key(example, last)],
                                   folderPins: [.folder(example.id, second.id)])
        let lessons = data.guide.flatMap(\.lessons)
        #expect(data.guide.map(\.id) == [first.id, second.id])
        #expect(lessons.map(\.id) == (documents + [last]).map { key(example, $0) })
        #expect(lessons.map(\.number) == Array(1...documents.count + 1))
        #expect(lessons.first?.introduction == "摘要")
        #expect(lessons.allSatisfy { $0.entry.mode == .example && !$0.entry.mode.writable })
    }

    @Test func sampleGuideNeverChangesOtherShelvesOrHidesUnfiledDocuments() {
        let folder = LibraryFolder(name: "阅读")
        let article = Document(title: "摘录", body: "", folderID: folder.id)
        let root = Document(title: "导语", body: "")
        for mode in [AccessMode.editor, .local, .readOnly, .example] {
            let library = shelf(mode == .example ? [article, root] : [article], folders: [folder], mode: mode)
            let home = LibraryHomeData(shelf: library, visits: [], pins: [], folderPins: [])
            #expect(home.guide.isEmpty)
            #expect(home.latest.count == library.library.documents.count)
        }
    }

    @Test func recentVisitsJoinByLibraryAndDocumentUsingCurrentTitleAndAccess() {
        let draft = Document(title: "旧标题", body: "")
        var edited = draft
        edited.title = "修订稿"
        let mine = shelf([edited])
        let shared = shelf([draft], mode: .readOnly)
        let missing = shelf([draft])
        let deleted = Document(title: "已移除", body: "")
        let visits = [visit(mine, draft, secondsAgo: 50), visit(missing, draft), visit(shared, draft),
                      visit(mine, deleted), visit(mine, draft, secondsAgo: 10, count: 5)]
        let recent = VisitedDocument.resolve(visits, in: [mine, shared])
        #expect(recent.map(\.id) == [key(shared, draft), key(mine, draft)])
        #expect(recent.map(\.entry.doc.title) == [draft.title, edited.title])
        #expect(recent.map(\.visit.count) == [1, 5])
        #expect(recent.first?.entry.mode == .readOnly)
        #expect(recent.first?.entry.libraryName == shared.library.root.lastPathComponent)

        let home = LibraryHomeData(shelf: mine, visits: visits,
                                   pins: [key(shared, draft), key(mine, deleted), key(mine, draft), key(mine, draft)],
                                   folderPins: [], now: now)
        #expect(home.recent.map(\.id) == [key(mine, draft)])
        #expect(home.pinned.map(\.id) == [key(mine, draft)])
    }

    @Test func pinsRemainInLocalOrderAndRootMeansUnfiledEvenWhenTagged() {
        let folder = LibraryFolder(name: "会签")
        let tagged = Document(title: "根目录", body: "", modified: now, tags: ["待办"])
        let untagged = Document(title: "已归档", body: "", modified: now.addingTimeInterval(-20), folderID: folder.id)
        let example = shelf([tagged, untagged], folders: [folder], mode: .example)
        let pins = [key(example, untagged), key(example, tagged)]
        let home = LibraryHomeData(shelf: example, visits: [], pins: pins, folderPins: [], now: now)
        #expect(home.pinned.map(\.id) == pins)
        #expect(home.latest.map(\.id) == Array(pins.reversed()))
        #expect(home.recent.isEmpty && home.folders.isEmpty)
        #expect(home.unfiledCount == 1)
        #expect(home.pinned.first?.mode == .example)
    }

    @Test func recentAndStaleUseDifferentClocksAndRespectTheCalendarBoundary() throws {
        let cutoff = try #require(Calendar.current.date(byAdding: .day, value: -90, to: now))
        let old = Document(title: "旧记录", body: "", modified: cutoff.addingTimeInterval(-1))
        let oldest = Document(title: "归档", body: "", modified: cutoff.addingTimeInterval(-2))
        let boundary = Document(title: "边界", body: "", modified: cutoff)
        let new = Document(title: "新记录", body: "", modified: now)
        let library = shelf([old, new, oldest, boundary])
        let home = LibraryHomeData(shelf: library, visits: [visit(library, oldest)], pins: [], folderPins: [], now: now)
        #expect(home.recent.map(\.entry.doc.id) == [oldest.id])
        #expect(home.stale.map(\.doc.id) == [oldest.id, old.id])
        #expect(home.latest.map(\.doc.id) == Array([new.id, boundary.id, old.id, oldest.id].prefix(BrowserLayout.homeLinks)))
        let allOld = LibraryHomeData(shelf: shelf([oldest, old]), visits: [], pins: [], folderPins: [], now: now)
        #expect(allOld.stale.map(\.doc.id) == [oldest.id, old.id])
    }

    @Test func frequentFoldersCountDirectVisitsOnceAndBreakTiesByLatestReading() {
        let parent = LibraryFolder(name: "部门")
        let a = LibraryFolder(name: "设计", parentID: parent.id)
        let b = LibraryFolder(name: "测试", parentID: parent.id)
        let c = LibraryFolder(name: "发布", parentID: parent.id)
        let fixed = LibraryFolder(name: "常驻空目录")
        let one = Document(title: "规格", body: "", folderID: a.id)
        let two = Document(title: "排期", body: "", folderID: a.id)
        let three = Document(title: "计划", body: "", folderID: b.id)
        let four = Document(title: "手册", body: "", folderID: c.id)
        let library = shelf([one, two, three, four], folders: [parent, a, b, c, fixed])
        let visits = [visit(library, one, secondsAgo: 12, count: 3), visit(library, two, secondsAgo: 25, count: 2),
                      visit(library, three, secondsAgo: 30, count: 4), visit(library, four, count: 4)]
        let pins: [Scope] = [.folder(UUID(), a.id), .library(library.id), .folder(library.id, UUID()),
                             .folder(library.id, fixed.id), .folder(library.id, fixed.id)]
        let data = LibraryHomeData(shelf: library, visits: visits, pins: [], folderPins: pins, now: now)
        #expect(data.folders.map(\.id) == [fixed.id, a.id, c.id, b.id])
        #expect(data.folders.map(\.count) == [0, 5, 4, 4])
        #expect(data.folders.filter(\.pinned).map(\.id) == [fixed.id])
        let afterClear = LibraryHomeData(shelf: library, visits: [], pins: [], folderPins: pins, now: now)
        #expect(afterClear.folders.map(\.id) == [fixed.id])
    }

    @Test func invalidCountsAndDatesAreIgnoredAndFolderTotalsCannotOverflow() {
        let folder = LibraryFolder(name: "周报")
        let a = Document(title: "本周", body: "", modified: now, folderID: folder.id)
        let b = Document(title: "下周", body: "", modified: now, folderID: folder.id)
        let library = shelf([a, b], folders: [folder])
        let invalid = [visit(library, a, count: 0), visit(library, b, count: -1),
                       RecentVisit(key: key(library, b), date: Date(timeIntervalSinceReferenceDate: .nan), count: 1)]
        #expect(VisitedDocument.resolve(invalid, in: [library]).isEmpty)
        let data = LibraryHomeData(shelf: library, visits: [visit(library, a, count: .max), visit(library, b)],
                                   pins: [], folderPins: [.folder(library.id, folder.id)], now: now)
        #expect(data.folders.count == 1)
        #expect(data.folders.first?.count == Int.max)
        #expect(data.stale.isEmpty)
    }

    @Test func plainSummaryKeepsPermissionsVisibleEvenWhenThereIsNothingToCount() {
        for mode in [AccessMode.local, .readOnly, .editor, .example] {
            let empty = shelf([], mode: mode)
            let summary = BrowserPageLayout.summary(shelf: empty, index: LibraryIndex(empty.library), folder: nil)
            #expect(summary == mode.label)
        }
    }

    @Test func plainSummaryDistinguishesAllFoldersFromImmediateChildrenAndCountsTheSelectedSubtree() {
        let first = LibraryFolder(name: "一级目录")
        let second = LibraryFolder(name: "二级目录", parentID: first.id)
        let leaf = LibraryFolder(name: "叶子目录", parentID: second.id)
        let root = Document(title: "未归档", body: "")
        let nested = Document(title: "归档文档", body: "", folderID: leaf.id)
        let source = shelf([root, nested], folders: [first, second, leaf], mode: .readOnly)
        let index = LibraryIndex(source.library)
        func parts(_ folder: UUID?) -> [String] {
            BrowserPageLayout.summary(shelf: source, index: index, folder: folder)
                .components(separatedBy: BrowserPageLayout.separator)
        }
        #expect(parts(nil) == [source.mode.label, "2 篇文档", "3 个文件夹"])
        #expect(parts(first.id) == [source.mode.label, "1 篇文档", "1 个子文件夹"])
        #expect(parts(leaf.id) == [source.mode.label, "1 篇文档"])
        #expect(parts(UUID()) == [source.mode.label])
    }

    @Test func emptyLibraryToleratesOrphanedHistory() {
        let empty = shelf([])
        let missing = Document(title: "缺失", body: "")
        let home = LibraryHomeData(shelf: empty, visits: [visit(empty, missing)], pins: [key(empty, missing)],
                                   folderPins: [.folder(empty.id, UUID())], now: now)
        #expect(home.unfiledCount == 0)
        #expect(home.stale.isEmpty && home.latest.isEmpty && home.recent.isEmpty)
        #expect(home.pinned.isEmpty && home.folders.isEmpty)
    }
}
