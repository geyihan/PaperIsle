import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct PublicationTests {
    private let fs = FileManager.default

    private struct Fixture {
        let base: URL
        let destination: URL
        let source: Library
        let id = UUID()

        func plan(_ library: Library, folder: UUID? = nil, after previous: PublicationPlan? = nil) throws -> PublicationPlan {
            try LibraryStore.planPublication(library, folderID: folder, to: destination, targetID: id,
                                             expectedRevision: previous?.preview.revision,
                                             expectedDigest: previous?.manifestDigest)
        }
    }

    private func withFixture(_ run: (Fixture) throws -> Void) throws {
        let base = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: base) }
        let destination = base.appending(path: "部门")
        try fs.createDirectory(at: destination, withIntermediateDirectories: false)
        let source = try LibraryStore.create(at: base.appending(path: "源"), name: "原始库")
        try run(.init(base: base, destination: destination, source: source))
    }

    private func manifest(_ library: Library) throws -> Data {
        try Data(contentsOf: library.root.appending(path: Policy.manifest))
    }

    private func writeNonSemanticEdit(_ library: Library) throws {
        var bytes = try manifest(library)
        bytes.append(contentsOf: "\n".utf8)
        try bytes.write(to: library.root.appending(path: Policy.manifest), options: .atomic)
    }

    @Test func previewIsReadOnlyAndWholePublicationHasStableIdentity() throws {
        try withFixture { context in
            let first = try context.plan(context.source)
            #expect(first.previous == nil && first.previousDigest == nil)
            #expect(try fs.contentsOfDirectory(atPath: context.destination.path).isEmpty)
            let target = try LibraryStore.publish(first)
            #expect(target.id == context.id && target.id != context.source.id)
            #expect(target.revision == first.preview.revision && target.revision != context.source.revision)
            #expect(try LibraryFormat.sha(manifest(target)) == first.manifestDigest)
            #expect(try manifest(target).count == first.bytes)
            #expect(throws: Problem.self) { try LibraryStore.publish(first) }
            let note = Document(title: "手册", body: "新增")
            var updated = try LibraryStore.save(note, in: context.source)
            updated = try LibraryStore.organize(.renameLibrary("部门手册"), in: updated)
            let next = try context.plan(updated, after: first)
            #expect(next.previous?.id == target.id && next.previous?.revision == target.revision)
            #expect(next.previousDigest == first.manifestDigest)
            #expect(try LibraryStore.load(at: context.destination).documents.isEmpty)
            let published = try LibraryStore.publish(next)
            #expect(published.id == target.id && published.revision != target.revision)
            #expect(published.name == updated.name)
            let current = try LibraryStore.load(at: context.destination)
            #expect(current.revision == published.revision && current.documents == updated.documents)
            #expect(throws: Problem.self) { try LibraryStore.publish(next) }
            #expect(throws: Problem.self) { try context.plan(updated, after: first) }
        }
    }

    private enum MarkdownCase {
        static let sourceDirectory = "原生源"
        static let libraryName = "原生库"
        static let folderName = "目录"
        static let title = "手册"
        static let initialBody = "初版"
        static let updatedBody = "修订"
    }

    @Test(arguments: [false, true])
    func markdownBodyEditRepublishesWithStableIdentity(singleFolder: Bool) throws {
        try withFixture { context in
            var source = try LibraryStore.createMarkdown(
                at: context.base.appending(path: MarkdownCase.sourceDirectory),
                name: MarkdownCase.libraryName
            )
            let folder = LibraryFolder(name: MarkdownCase.folderName)
            source = try LibraryStore.organize(.create(folder), in: source)
            source = try LibraryStore.save(
                Document(title: MarkdownCase.title, body: MarkdownCase.initialBody, folderID: folder.id),
                in: source
            )
            let scope = singleFolder ? folder.id : nil
            let first = try context.plan(source, folder: scope)
            let initial = try LibraryStore.publish(first)
            let initialVersions = try LibraryFormat.Manifest.validated(manifest(initial)).documents.map(\.version)

            var changed = try #require(source.documents.first)
            changed.body = MarkdownCase.updatedBody
            source = try LibraryStore.save(changed, in: source)

            let second = try context.plan(source, folder: scope, after: first)
            _ = try LibraryStore.publish(second)

            let destination = try LibraryStore.load(at: context.destination)
            let reloaded = try LibraryStore.load(at: source.root)
            let publishedDocument = try #require(destination.documents.first)
            let sourceDocument = try #require(reloaded.documents.first)
            #expect(destination.documents.map(\.id) == [changed.id])
            #expect(reloaded.documents.map(\.id) == [changed.id])
            #expect(publishedDocument.id == changed.id && publishedDocument.body == MarkdownCase.updatedBody)
            #expect(sourceDocument.id == changed.id && sourceDocument.body == MarkdownCase.updatedBody)

            let versionsBefore = try LibraryFormat.Manifest.validated(manifest(destination)).documents.map(\.version)
            #expect(versionsBefore != initialVersions)
            let third = try context.plan(source, folder: scope, after: second)
            let repeated = try LibraryStore.publish(third)
            let versionsAfter = try LibraryFormat.Manifest.validated(manifest(repeated)).documents.map(\.version)
            #expect(versionsAfter == versionsBefore)

            try writeNonSemanticEdit(repeated)
            #expect(throws: Problem.self) { try context.plan(source, folder: scope, after: third) }
        }
    }

    @Test func folderProjectionKeepsEmptyDescendantsAndOmitsPrivateBindings() throws {
        try withFixture { context in
            let parent = LibraryFolder(name: "私人", profile: .init(summary: "父目录简介"))
            var root = LibraryFolder(name: "说明", parentID: parent.id, profile: .init(summary: "给同事", owner: "李"))
            let empty = LibraryFolder(name: "留空", parentID: root.id)
            var source = context.source
            for folder in [parent, root, empty] { source = try LibraryStore.organize(.create(folder), in: source) }
            let linked = Document(title: "公开", body: "示例", folderID: root.id)
            let secret = Document(title: "内部", body: "不公开", folderID: parent.id)
            let list = Document(title: "目录", body: "[[公开]] 与 [[内部]]", folderID: root.id)
            for note in [linked, secret, list] { source = try LibraryStore.save(note, in: source) }
            let original = try manifest(source)
            let first = try context.plan(source, folder: root.id)
            root.parentID = nil
            #expect(first.preview.folders == [root, empty])
            #expect(first.preview.documents.map(\.id) == [list.id, linked.id])
            #expect(first.preview.documents.first?.references == [linked.title: linked.id])
            #expect(first.preview.documents.first?.body == list.body)
            let published = try LibraryStore.publish(first)
            let reopened = try LibraryStore.load(at: context.destination)
            #expect(reopened.documents == first.preview.documents)
            let json = String(decoding: try manifest(published), as: UTF8.self)
            for text in [parent.id.uuidString, secret.id.uuidString, parent.name, source.name, source.id.uuidString] {
                #expect(!json.contains(text))
            }
            #expect(try manifest(source) == original)
            source = try LibraryStore.organize(.rename(root.id, "团队文档"), in: source)
            source = try LibraryStore.organize(.moveDocuments([list.id, linked.id], parent.id), in: source)
            let next = try context.plan(source, folder: root.id, after: first)
            #expect(next.preview.name == "团队文档")
            #expect(next.preview.folders.last == empty && next.preview.documents.isEmpty)
            _ = try LibraryStore.publish(next)
            #expect(try LibraryStore.load(at: context.destination).documents.isEmpty)
            #expect(try fs.contentsOfDirectory(atPath: context.destination.appending(path: LibraryFormat.wiki).path).isEmpty)
        }
    }

    @Test func editRetainsSharedOriginalUntilLastReferenceAndPreservesLooseFiles() throws {
        try withFixture { context in
            let attachment = context.base.appending(path: "使用.txt")
            try "共用原件".write(to: attachment, atomically: true, encoding: .utf8)
            var source = context.source
            for title in ["一", "二"] {
                source = try LibraryStore.save(Document(title: title, body: "原版"), in: source, importing: [attachment])
            }
            let first = try context.plan(source)
            let published = try LibraryStore.publish(first)
            let usage = try LibraryStore.usage(of: published)
            #expect(first.bytes == usage.manifestBytes + usage.contentBytes)
            #expect(usage.originals.count == 1)
            let loose = published.root.appending(path: LibraryFormat.wiki).appending(path: "私人记录")
            try "保留".write(to: loose, atomically: true, encoding: .utf8)
            let firstPage = try #require(source.documents.first)
            let shared = try #require(firstPage.sources.first)
            let blob = try LibraryStore.sourceURL(shared, in: published)
            var changed = firstPage
            changed.body = "已更新"
            source = try LibraryStore.save(changed, in: source, removing: [shared.id])
            let next = try context.plan(source, after: first)
            _ = try LibraryStore.publish(next)
            #expect(try Data(contentsOf: blob) == Data(contentsOf: attachment))
            #expect(try LibraryStore.load(at: published.root).documents == source.documents)
            let secondPage = try #require(source.documents.last)
            let secondID = try #require(secondPage.sources.first?.id)
            source = try LibraryStore.save(secondPage, in: source, removing: [secondID])
            _ = try LibraryStore.publish(context.plan(source, after: next))
            #expect(!fs.fileExists(atPath: blob.path))
            #expect(try String(contentsOf: loose, encoding: .utf8) == "保留")
        }
    }

    @Test func emptyPathCannotBeReplacedOrPopulatedAfterApproval() throws {
        try withFixture { context in
            let preview = try context.plan(context.source)
            let other = context.base.appending(path: "移走")
            try fs.moveItem(at: context.destination, to: other)
            try fs.createDirectory(at: context.destination, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try LibraryStore.publish(preview) }
            #expect(try fs.contentsOfDirectory(atPath: context.destination.path).isEmpty)
            let fresh = try context.plan(context.source)
            let loose = context.destination.appending(path: "意外文件")
            try "保留".write(to: loose, atomically: true, encoding: .utf8)
            #expect(throws: Problem.self) { try LibraryStore.publish(fresh) }
            #expect(throws: Problem.self) { try context.plan(context.source) }
            #expect(try fs.contentsOfDirectory(atPath: context.destination.path) == [loose.lastPathComponent])
        }
    }

    @Test func missingNestedLinkedAndMismatchedTargetsAreRejected() throws {
        try withFixture { context in
            let nested = context.source.root.appending(path: "内层")
            try fs.createDirectory(at: nested, withIntermediateDirectories: false)
            let alias = context.base.appending(path: "别名")
            try fs.createSymbolicLink(at: alias, withDestinationURL: context.destination)
            let parentAlias = context.base.appending(path: "上层")
            try fs.createSymbolicLink(at: parentAlias, withDestinationURL: context.base)
            let missing = context.base.appending(path: "未挂载")
            let paths = [context.source.root, context.base, nested, alias, missing,
                         parentAlias.appending(path: context.destination.lastPathComponent)]
            for target in paths {
                #expect(throws: Problem.self) {
                    try LibraryStore.planPublication(context.source, folderID: nil, to: target, targetID: context.id,
                                                     expectedRevision: nil)
                }
            }
            #expect(!fs.fileExists(atPath: missing.path))
            #expect(throws: Problem.self) { try context.plan(context.source, folder: UUID()) }
            #expect(throws: Problem.self) {
                try LibraryStore.planPublication(context.source, folderID: nil, to: context.destination,
                                                 targetID: context.source.id, expectedRevision: nil)
            }
            let first = try context.plan(context.source)
            let published = try LibraryStore.publish(first)
            #expect(throws: Problem.self) {
                try LibraryStore.planPublication(context.source, folderID: nil, to: context.destination,
                                                 targetID: UUID(), expectedRevision: published.revision)
            }
            for bad in ["", "无效摘要", first.manifestDigest.uppercased()] {
                #expect(throws: Problem.self) {
                    try LibraryStore.planPublication(context.source, folderID: nil, to: context.destination,
                                                     targetID: context.id, expectedRevision: published.revision,
                                                     expectedDigest: bad)
                }
            }
            try fs.moveItem(at: context.destination, to: missing)
            #expect(throws: Problem.self) { try context.plan(context.source, after: first) }
            #expect(!fs.fileExists(atPath: context.destination.path))
        }
    }

    @Test func onlyRegularFinderMetadataIsAllowedInAFreshDestination() throws {
        try withFixture { context in
            let metadata = context.destination.appending(path: ".DS_Store")
            try fs.createSymbolicLink(at: metadata, withDestinationURL: context.source.root)
            #expect(throws: Problem.self) { try context.plan(context.source) }
            try fs.removeItem(at: metadata)
            let bytes = Data("访达".utf8)
            try bytes.write(to: metadata)
            _ = try LibraryStore.publish(context.plan(context.source))
            #expect(try Data(contentsOf: metadata) == bytes)
        }
    }

    @Test func stalePreviewsAndManualManifestEditsCannotOverwriteEitherLibrary() throws {
        try withFixture { context in
            let stale = try context.plan(context.source)
            let source = try LibraryStore.save(.init(title: "新笔记", body: "新内容"), in: context.source)
            #expect(throws: Problem.self) { try LibraryStore.publish(stale) }
            let unchangedRevision = try context.plan(source)
            try writeNonSemanticEdit(source)
            #expect(throws: Problem.self) { try LibraryStore.publish(unchangedRevision) }
            #expect(try fs.contentsOfDirectory(atPath: context.destination.path).isEmpty)
            let first = try context.plan(source)
            let published = try LibraryStore.publish(first)
            let next = try context.plan(source, after: first)
            try writeNonSemanticEdit(published)
            let before = try manifest(published)
            #expect(throws: Problem.self) { try LibraryStore.publish(next) }
            #expect(throws: Problem.self) { try context.plan(source, after: first) }
            #expect(try manifest(published) == before)
        }
    }

    @Test func sharedReaderBlocksCommitAndExternalWritesInvalidatePreviews() throws {
        try withFixture { context in
            let first = try context.plan(context.source)
            let published = try LibraryStore.publish(first)
            let next = try context.plan(context.source, after: first)
            _ = try withExtendedLifetime(LibraryFiles(context.destination)) {
                #expect(throws: Problem.self) { try LibraryStore.publish(next) }
            }
            let changed = try LibraryStore.save(.init(title: "同事修改", body: "保留"), in: published)
            #expect(throws: Problem.self) { try LibraryStore.publish(next) }
            #expect(try LibraryStore.load(at: context.destination).documents == changed.documents)
        }
    }

    @Test func loosePathCollisionRollsBackNewFilesAndLeavesPriorManifestReadable() throws {
        try withFixture { context in
            let first = try context.plan(context.source)
            let published = try LibraryStore.publish(first)
            let before = try manifest(published)
            var source = context.source
            for name in ["甲", "乙", "丙"] {
                source = try LibraryStore.save(.init(title: name, body: "内容"), in: source)
            }
            let next = try context.plan(source, after: first)
            let parsed = try LibraryFormat.Manifest.validated(manifest(source))
            let entry = try #require(parsed.documents.first)
            let loose = published.root.appending(path: entry.path)
            try fs.copyItem(at: source.root.appending(path: entry.path), to: loose)
            #expect(throws: Problem.self) { try LibraryStore.publish(next) }
            #expect(try manifest(published) == before)
            #expect(try LibraryStore.load(at: context.destination).documents.isEmpty)
            #expect(try fs.contentsOfDirectory(atPath: loose.deletingLastPathComponent().path) == [loose.lastPathComponent])
        }
    }

    @Test func changedOriginalOnEitherSideAbortsWithoutAdvancingRevision() throws {
        try withFixture { context in
            let attachment = context.base.appending(path: "数据.txt")
            let bytes = Data("已审核原件".utf8)
            try bytes.write(to: attachment)
            let source = try LibraryStore.save(.init(title: "说明", body: "资料"),
                                               in: context.source, importing: [attachment])
            let original = try #require(source.documents.first?.sources.first)
            let sourceFile = try LibraryStore.sourceURL(original, in: source)
            let first = try context.plan(source)
            try Data("未审核替换".utf8).write(to: sourceFile)
            #expect(throws: Problem.self) { try LibraryStore.publish(first) }
            #expect(try fs.contentsOfDirectory(atPath: context.destination.path).isEmpty)
            try bytes.write(to: sourceFile)
            let published = try LibraryStore.publish(first)
            let targetFile = try LibraryStore.sourceURL(original, in: published)
            let targetManifest = try manifest(published)
            let renamed = try LibraryStore.organize(.renameLibrary("新名称"), in: source)
            let next = try context.plan(renamed, after: first)
            let changed = Data("他人修改".utf8)
            try changed.write(to: targetFile)
            #expect(throws: Problem.self) { try LibraryStore.publish(next) }
            #expect(try manifest(published) == targetManifest)
            #expect(try Data(contentsOf: targetFile) == changed)
            #expect(try Data(contentsOf: sourceFile) == bytes)
        }
    }
}
