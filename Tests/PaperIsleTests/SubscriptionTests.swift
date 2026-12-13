import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct SubscriptionTests {
    private let id = UUID()
    private func library(_ docs: [Document], folders: [LibraryFolder] = [], identity: UUID? = nil) -> Library {
        Library(id: identity ?? id, name: "交付", revision: UUID(), root: FileManager.default.temporaryDirectory,
                documents: docs, folders: folders)
    }

    @Test func refreshComparesAgainstLastReadRatherThanPreviousRefresh() throws {
        let stable = Document(title: "保留", body: "正文")
        var renamed = Document(title: "旧标题", body: "正文")
        let removed = Document(title: "已撤回标题", body: "原文")
        let added = Document(title: "保留", body: "同名新文档")
        let initial = library([stable, renamed, removed])
        let baseline = LibraryBaseline(initial)
        #expect(baseline.changeCount(in: library([removed, renamed, stable])) == 0)
        renamed.title = "新标题"
        #expect(baseline.changeCount(in: library([stable, renamed, removed])) == 1)
        let now = library([stable, renamed, added])
        let changes = baseline.changes(in: now)
        #expect(changes.map(\.kind) == [.modified, .added, .removed])
        #expect(changes.map(\.id) == [renamed.id, added.id, removed.id])
        #expect(changes.first?.previous == "旧标题")
        #expect(changes.last?.title == "已撤回标题")
        #expect(baseline.changeCount(in: library([stable], identity: UUID())) == 0)
        #expect(LibraryBaseline(now).changeCount(in: now) == 0)
    }

    @Test func organizationAndContentChangesDoNotNeedModifiedTime() throws {
        let root = LibraryFolder(name: "原上级")
        let child = LibraryFolder(name: "子目录", parentID: root.id)
        let folders = [child, root]
        let doc = Document(title: "资料", body: "正文", folderID: child.id, tags: ["实施"])
        let base = LibraryBaseline(library([doc], folders: folders))
        let other = LibraryFolder(id: root.id, name: "新上级")
        #expect(base.changeCount(in: library([doc], folders: [other, child])) == 1)
        let updates: [(inout Document) -> Void] = [
            { $0.body = "不同正文" }, { $0.folderID = nil }, { $0.tags = ["验收"] },
            { $0.attributes = ["日期": "周五"] }, { $0.position = 5 },
            { $0.references = ["关联": UUID()] },
            { $0.sources = [Source(name: "附件.txt", digest: "digest", segments: [])] }
        ]
        for update in updates {
            var changed = doc
            update(&changed)
            let snapshot = library([changed], folders: folders)
            #expect(base.changeCount(in: snapshot) == 1)
        }
    }

    @Test func archivedStateOmitsContentAndRejectsInvalidFingerprintsAndDuplicates() throws {
        let doc = Document(title: "唯一标题", body: "内文不得保存", tags: ["标签不得保存"],
                           attributes: ["备注": "内部批注"])
        let snapshot = library([doc])
        let encoded = try JSONEncoder().encode(LibraryBaseline(snapshot))
        let readable = String(decoding: encoded, as: UTF8.self)
        #expect(readable.contains(doc.title))
        #expect(!readable.contains("内文不得保存") && !readable.contains("标签不得保存") && !readable.contains("内部批注"))
        #expect(try JSONDecoder().decode(LibraryBaseline.self, from: encoded).changeCount(in: snapshot) == 0)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let rows = try #require(object["items"] as? [[String: Any]])
        object["items"] = rows + rows
        let duplicate = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: Problem.self) { try JSONDecoder().decode(LibraryBaseline.self, from: duplicate) }
        var invalid = try #require(rows.first)
        invalid["fingerprint"] = Data("短".utf8).base64EncodedString()
        object["items"] = [invalid]
        let malformed = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: Problem.self) { try JSONDecoder().decode(LibraryBaseline.self, from: malformed) }
    }
    @Test func acknowledgingOneDoesNotSilenceOtherChangesAcrossRefreshes() async throws {
        var renamed = Document(title: "旧名称", body: "正文")
        let withdrawn = Document(title: "旧名称", body: "另一份资料")
        let added = Document(title: "旧名称", body: "保密内容")
        let initial = LibraryBaseline(library([renamed, withdrawn]))
        renamed.title = "新名称"
        let now = library([renamed, added])
        let shelf = Shelf(library: now, mode: .readOnly)
        let report = try #require(await SubscriptionSnapshot.compare(shelf, with: initial))
        #expect(report.rows(nil).count == 3)
        #expect(report.rows(.added).map(\.id) == [added.id])
        #expect(report.rows(.modified).map(\.previous) == ["旧名称"])
        #expect(report.rows(.removed).map(\.id) == [withdrawn.id])
        let partial = try initial.acknowledging([renamed.id], in: now)
        let key = SubscriptionSnapshot.Key(shelf: shelf, baseline: partial)
        let visible = report.subtracting([renamed.id], newKey: key)
        #expect(visible.key != report.key)
        #expect(visible.rows(.modified).isEmpty)
        #expect(visible.rows(nil).map(\.id) == partial.changes(in: now).map(\.id))
        let bytes = try JSONEncoder().encode(partial)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(!text.contains("sessionID") && !text.contains("保密内容") && !text.contains("overflow"))
        let reopened = try JSONDecoder().decode(LibraryBaseline.self, from: bytes)
        #expect(SubscriptionSnapshot.Key(shelf: shelf, baseline: reopened) != key)
        #expect(reopened.changes(in: now).map(\.id) == [added.id, withdrawn.id])
        let read = try reopened.acknowledging([added.id, withdrawn.id], in: now)
        #expect(read.changeCount(in: now) == 0)
        renamed.body = "后续修订"
        #expect(read.changes(in: library([renamed, added, withdrawn])).map(\.kind) == [.modified, .added])
    }

    @Test func invalidOrStaleAcknowledgementsAreRejectedAsAUnit() async throws {
        let stable = Document(title: "留存", body: "")
        let added = Document(title: "新增", body: "")
        let baseline = LibraryBaseline(library([stable]))
        let now = library([stable, added])
        let wrong = library([stable, added], identity: UUID())
        let duplicate = library([stable, added, added])
        #expect(throws: Problem.self) { try baseline.acknowledging([], in: now) }
        #expect(throws: Problem.self) { try baseline.acknowledging([added.id], in: wrong) }
        #expect(throws: Problem.self) { try baseline.acknowledging([added.id], in: duplicate) }
        #expect(throws: Problem.self) { try baseline.acknowledging([UUID(), added.id], in: now) }
        #expect(throws: Problem.self) { try baseline.acknowledging([stable.id, added.id], in: now) }
        #expect(baseline.changeCount(in: now) == 1)
        for mode in [AccessMode.editor, .local, .example] {
            #expect(await SubscriptionSnapshot.compare(.init(library: now, mode: mode), with: baseline) == nil)
        }
        #expect(await SubscriptionSnapshot.compare(.init(library: wrong, mode: .readOnly), with: baseline) == nil)
    }

    @Test func fullReplacementCanAcknowledgeAdditionsBeforeRemovalsWithinBoundedArchive() throws {
        let old = (0..<Policy.maxTopics).map { Document(title: "原文 \($0)", body: "") }
        let new = (0..<Policy.maxTopics).map { Document(title: "发布 \($0)", body: "") }
        let full = library(new)
        let partial = try LibraryBaseline(library(old)).acknowledging(Set(new.map(\.id)), in: full)
        let data = try JSONEncoder().encode(partial)
        let decoded = try JSONDecoder().decode(LibraryBaseline.self, from: data)
        #expect(decoded.changes(in: full).map(\.id) == old.map(\.id))
        var archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(archive["items"] as? [[String: Any]])
        let overflow = try #require(archive["overflow"] as? [[String: Any]])
        #expect(rows.count == Policy.maxTopics && overflow.count == Policy.maxTopics)
        archive["overflow"] = rows
        let duplicate = try JSONSerialization.data(withJSONObject: archive)
        #expect(throws: Problem.self) { try JSONDecoder().decode(LibraryBaseline.self, from: duplicate) }
        let latest = Document(title: "下一轮", body: "")
        let next = library([latest])
        let removed = try #require(old.first)
        #expect(throws: Problem.self) { try decoded.acknowledging([latest.id], in: next) }
        let balanced = try decoded.acknowledging([removed.id, latest.id], in: next)
        #expect(balanced.changeCount(in: next) == old.count + new.count - 1)
    }
}
