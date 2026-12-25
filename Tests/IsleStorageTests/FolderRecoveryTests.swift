import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct FolderRecoveryTests {
    private let fs = FileManager.default

    private func withLibrary(_ test: (URL, Library) throws -> Void) throws {
        let dir = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        let library = try LibraryStore.create(at: dir.appending(path: "项目"), name: "项目")
        try test(dir, library)
    }

    private func manifest(_ url: URL) throws -> Data {
        try Data(contentsOf: url.appending(path: Policy.manifest))
    }

    @Test func documentRecoveryKeepsLiveRanksAfterReorderingAndReload() throws {
        try withLibrary { dir, base in
            let archive = dir.appending(path: "文档回收")
            let a = Document(title: "甲", body: "原文")
            let b = Document(title: "乙", body: "原文")
            let c = Document(title: "丙", body: "原文")
            var library = base
            for doc in [a, b, c] { library = try LibraryStore.save(doc, in: library) }
            library = try LibraryStore.organize(.orderDocuments(nil, [a.id, b.id, c.id]), in: library)
            let archived = try #require(library.documents.first { $0.id == b.id })
            library = try LibraryStore.remove(archived, from: library, backupAt: archive)
            let before = try manifest(archive)
            library = try LibraryStore.organize(.orderDocuments(nil, [c.id, a.id]), in: library)
            let live = library.documents
            let restored = try LibraryStore.restore(from: archive, in: library)
            #expect(restored.documents.filter { $0.id != b.id } == live)
            #expect(try manifest(archive) == before)
            library = try LibraryStore.load(at: restored.root)
            #expect(library.documents == restored.documents)
            for id in [a.id, b.id] {
                var doc = try #require(library.documents.first { $0.id == id })
                doc.body += "修订"
                library = try LibraryStore.save(doc, in: library)
                let sorted = library.documents.sorted { ($0.position ?? .max) < ($1.position ?? .max) }
                #expect(sorted.map(\.id) == [c.id, a.id, b.id])
                #expect(sorted.compactMap(\.position) == Array(sorted.indices))
            }
        }
    }

    @Test func folderRecoveryReassignsOnlyConflictingSiblingRank() throws {
        try withLibrary { dir, base in
            let archive = dir.appending(path: "整树回收")
            let x = LibraryFolder(name: "甲"), z = LibraryFolder(name: "丙")
            let y = LibraryFolder(name: "乙", profile: FolderProfile(owner: "小组"))
            let child = LibraryFolder(name: "内部", parentID: y.id)
            var library = base
            for row in [x, y, z, child] { library = try LibraryStore.organize(.create(row), in: library) }
            library = try LibraryStore.organize(.orderFolders(nil, [x.id, y.id, z.id]), in: library)
            library = try LibraryStore.organize(.orderFolders(y.id, [child.id]), in: library)
            let originalChild = try #require(library.folders.first { $0.id == child.id })
            library = try LibraryStore.removeFolder(y.id, from: library, backupAt: archive)
            library = try LibraryStore.organize(.orderFolders(nil, [z.id, x.id]), in: library)
            let restored = try LibraryStore.restoreFolder(from: archive, in: library)
            library = try LibraryStore.load(at: restored.root)
            #expect(library.folders == restored.folders)
            library = try LibraryStore.organize(.rename(y.id, "新名称"), in: library)
            let siblings = library.folders.filter { $0.parentID == nil }
                .sorted { ($0.profile?.order ?? .max) < ($1.profile?.order ?? .max) }
            #expect(siblings.map(\.id) == [z.id, x.id, y.id])
            #expect(siblings.compactMap(\.profile?.order) == Array(siblings.indices))
            #expect(siblings.last?.profile?.owner == y.profile?.owner)
            #expect(library.folders.contains(originalChild))
        }
    }

    @Test func deletedParentClearsOldRanksWithoutChangingRootRanks() throws {
        try withLibrary { dir, base in
            let folderBackup = dir.appending(path: "文件夹副本")
            let documentBackup = dir.appending(path: "文档副本")
            let parent = LibraryFolder(name: "原目录")
            let child = LibraryFolder(name: "项目", parentID: parent.id, profile: FolderProfile(owner: "负责人"))
            let note = Document(title: "记录", body: "正文", folderID: parent.id)
            var library = try LibraryStore.organize(.create(parent), in: base)
            library = try LibraryStore.organize(.create(child), in: library)
            library = try LibraryStore.organize(.orderFolders(parent.id, [child.id]), in: library)
            library = try LibraryStore.save(note, in: library)
            library = try LibraryStore.organize(.orderDocuments(parent.id, [note.id]), in: library)
            let page = try #require(library.documents.first)
            library = try LibraryStore.remove(page, from: library, backupAt: documentBackup)
            library = try LibraryStore.removeFolder(child.id, from: library, backupAt: folderBackup)
            library = try LibraryStore.organize(.removeEmpty(parent.id), in: library)
            library = try LibraryStore.restoreFolder(from: folderBackup, in: library)
            library = try LibraryStore.restore(from: documentBackup, in: library)
            let reloaded = try LibraryStore.load(at: library.root)
            let folder = try #require(reloaded.folders.first { $0.id == child.id })
            let doc = try #require(reloaded.documents.first { $0.id == note.id })
            #expect(folder.parentID == nil && folder.profile == child.profile)
            #expect(doc.folderID == nil && doc.position == nil)
        }
    }

    @Test func ranksUseVacantSlotAtLimitAndRejectInvalidValues() throws {
        for valid in [Details.documentRanks, Details.folderRanks] {
            let first = valid.lowerBound
            let last = try #require(valid.last)
            #expect(try Details.restoredRank(last, occupied: [first], in: valid) == last)
            #expect(try Details.restoredRank(last, occupied: [last], in: valid) == first)
            #expect(throws: Problem.self) { try Details.restoredRank(valid.upperBound, occupied: [], in: valid) }
            #expect(throws: Problem.self) { try Details.restoredRank(first, occupied: [valid.upperBound], in: valid) }
        }
    }

    @Test func archiveRetainsSourceBytesProfilesTagsReferencesAndEmptyBranches() throws {
        try withLibrary { dir, base in
            let parent = LibraryFolder(name: "部门")
            let top = LibraryFolder(name: "交付", parentID: parent.id,
                                    profile: FolderProfile(summary: "交付简介", owner: "甲", color: .blue, icon: .project))
            let child = LibraryFolder(name: "上线", parentID: top.id)
            let sibling = LibraryFolder(name: "公开", parentID: parent.id)
            let empty = LibraryFolder(name: "空白", parentID: child.id)
            var library = base
            for row in [parent, top, child, empty, sibling] {
                library = try LibraryStore.organize(.create(row), in: library)
            }
            library = try LibraryStore.organize(.orderFolders(parent.id, [sibling.id, top.id]), in: library)
            let shared = dir.appending(path: "公共资料.txt")
            let secret = dir.appending(path: "私有资料.md")
            try "一份原件共用".write(to: shared, atomically: true, encoding: .utf8)
            try "独有的内容".write(to: secret, atomically: true, encoding: .utf8)
            let retained = Document(title: "公开信息", body: "可发送", folderID: sibling.id)
            let original = Document(title: "原文", body: "仅内部", folderID: child.id, tags: ["内部"])
            let linked = Document(title: "链接", body: "[[原文]]", folderID: top.id,
                                  attributes: ["维护人": "乙"])
            library = try LibraryStore.save(retained, in: library, importing: [shared])
            library = try LibraryStore.save(original, in: library, importing: [secret, shared])
            library = try LibraryStore.save(linked, in: library)
            library = try LibraryStore.organize(.orderDocuments(top.id, [linked.id]), in: library)
            let archived = dir.appending(path: "副本")
            let after = try LibraryStore.removeFolder(top.id, from: library, backupAt: archived)
            let info = try LibraryStore.recoveryInfo(at: archived)
            #expect(info.isFolder && info.libraryID == library.id && info.itemID == top.id)
            #expect(info.parentID == parent.id && info.title == top.name)
            #expect(info.folderCount == 3 && info.documentCount == 2)
            let backup = try LibraryStore.load(at: archived)
            #expect(backup.folders.map(\.id) == [top.id, child.id, empty.id])
            #expect(backup.folders.first?.parentID == nil)
            #expect(backup.documents.first?.references[original.title] == original.id)
            #expect(backup.documents.first?.position == 0)
            #expect(backup.documents.first?.attributes == linked.attributes)
            #expect(after.documents.map(\.id) == [retained.id])
            #expect(after.folders.map(\.id) == [parent.id, sibling.id])
            let published = try LibraryStore.export(after, to: dir.appending(path: "公开副本"))
            #expect(published.folders == after.folders && published.documents == after.documents)
            let originalFolder = try fs.contentsOfDirectory(atPath: after.root.appending(path: Policy.originals).path)
            let publicFolder = try fs.contentsOfDirectory(atPath: published.root.appending(path: Policy.originals).path)
            #expect(originalFolder.count == 1 && publicFolder == originalFolder)
            #expect(!String(decoding: try manifest(published.root), as: UTF8.self).contains(top.name))
            let unchanged = try manifest(archived)
            let renamed = try LibraryStore.organize(.rename(parent.id, "部门改名"), in: after)
            let restored = try LibraryStore.restoreFolder(from: archived, in: renamed, expectedID: top.id)
            #expect(restored.folders.first?.name == "部门改名")
            #expect(restored.folders.dropFirst().elementsEqual(library.folders.dropFirst()))
            #expect(restored.documents == library.documents)
            let reopened = try LibraryStore.load(at: restored.root)
            #expect(reopened.documents == restored.documents && reopened.folders == restored.folders)
            #expect(try manifest(archived) == unchanged)
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archived, in: restored) }
        }
    }

    @Test func emptySubtreeFallbackToRootAndNameConflicts() throws {
        try withLibrary { dir, base in
            let parent = LibraryFolder(name: "项目")
            let root = LibraryFolder(name: "API", parentID: parent.id)
            let empty = LibraryFolder(name: "空白", parentID: root.id)
            var library = base
            for row in [parent, root, empty] { library = try LibraryStore.organize(.create(row), in: library) }
            let archive = dir.appending(path: "备份")
            let removed = try LibraryStore.removeFolder(root.id, from: library, backupAt: archive)
            #expect(try LibraryStore.recoveryInfo(at: archive).documentCount == 0)
            let noParent = try LibraryStore.organize(.removeEmpty(parent.id), in: removed)
            let conflict = LibraryFolder(name: "api")
            let blocked = try LibraryStore.organize(.create(conflict), in: noParent)
            let before = try manifest(blocked.root)
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archive, in: blocked) }
            #expect(try manifest(blocked.root) == before)
            let renamed = try LibraryStore.organize(.rename(conflict.id, "另一个"), in: blocked)
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archive, in: renamed, expectedID: UUID()) }
            let other = try LibraryStore.create(at: dir.appending(path: "另一个"), name: "另一个")
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archive, in: other) }
            let restored = try LibraryStore.restoreFolder(from: archive, in: renamed)
            let replacement = try #require(restored.folders.first { $0.id == root.id })
            #expect(replacement.parentID == nil && restored.folders.last == empty)
        }
    }

    @Test func archiveRejectsInvalidTargetsAndRollsBackAConflictingRestore() throws {
        try withLibrary { dir, base in
            let source = dir.appending(path: "资料.txt")
            try "正文".write(to: source, atomically: true, encoding: .utf8)
            let original = try LibraryStore.importFiles([ImportFile(url: source, folders: ["目录"])], into: base)
            let top = try #require(original.folders.first)
            let before = try manifest(original.root)
            for target in [base.root.appending(path: "非法"), source] {
                #expect(throws: Problem.self) { try LibraryStore.removeFolder(top.id, from: original, backupAt: target) }
            }
            let archive = dir.appending(path: "备份")
            #expect(throws: Problem.self) { try LibraryStore.removeFolder(UUID(), from: original, backupAt: archive) }
            #expect(try manifest(original.root) == before)
            let after = try LibraryStore.removeFolder(top.id, from: original, backupAt: archive)
            let afterBytes = try manifest(after.root)
            #expect(throws: Problem.self) { try LibraryStore.restore(from: archive, in: after) }
            let saved = try JSONDecoder().decode(LibraryFormat.Manifest.self, from: manifest(archive))
            let markdown = try #require(saved.documents.first)
            let target = after.root.appending(path: markdown.path)
            let conflict = Data("其他文件".utf8)
            try conflict.write(to: target)
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archive, in: after) }
            #expect(try Data(contentsOf: target) == conflict)
            #expect(try fs.contentsOfDirectory(atPath: after.root.appending(path: Policy.originals).path).isEmpty)
            #expect(try manifest(after.root) == afterBytes)
            try fs.removeItem(at: target)
            try conflict.write(to: archive.appending(path: markdown.path))
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archive, in: after) }
            #expect(try manifest(after.root) == afterBytes)
        }
    }

    @Test func rejectMalformedArchivesAndRollBackUncommittedBackup() throws {
        try withLibrary { dir, base in
            let top = LibraryFolder(name: "独立")
            let library = try LibraryStore.organize(.create(top), in: base)
            let archive = dir.appending(path: "备份")
            let reduced = try LibraryStore.removeFolder(top.id, from: library, backupAt: archive)
            var bad = try JSONDecoder().decode(LibraryFormat.Manifest.self, from: manifest(archive))
            bad.folders?.append(LibraryFolder(name: "无关"))
            try bad.encoded().write(to: archive.appending(path: Policy.manifest))
            #expect(throws: Problem.self) { try LibraryStore.recoveryInfo(at: archive) }
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archive, in: reduced) }
            bad.folders = [top]
            bad.folderRecovery = FolderRecovery(rootID: top.id, parentID: top.id, nextSiblingID: nil)
            #expect(throws: Problem.self) { try bad.validate() }
            let destination = dir.appending(path: "未完成")
            #expect(throws: Problem.self) {
                let storage = try LibraryFiles(destination, writing: true, fresh: true)
                try storage.withPreparedBackup(try self.manifest(reduced.root), contents: [:]) {
                    throw LibraryFormat.changed
                }
            }
            #expect(!fs.fileExists(atPath: destination.path))
        }
    }

    @Test func originalSingleDocumentArchiveRemainsReadable() throws {
        try withLibrary { dir, base in
            let item = Document(title: "旧备份", body: "单篇")
            let library = try LibraryStore.save(item, in: base)
            let archive = dir.appending(path: "恢复")
            let after = try LibraryStore.remove(try #require(library.documents.first), from: library, backupAt: archive)
            let info = try LibraryStore.recoveryInfo(at: archive)
            #expect(!info.isFolder && info.itemID == item.id && info.libraryID == library.id)
            #expect(info.title == item.title && info.documentCount == 1 && info.folderCount == 0)
            #expect(throws: Problem.self) { try LibraryStore.restoreFolder(from: archive, in: after) }
            #expect(try LibraryStore.restore(from: archive, in: after).documents == library.documents)
        }
    }
}
