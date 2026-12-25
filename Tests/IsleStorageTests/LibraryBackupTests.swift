import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import IsleCore
@testable import IsleStorage

struct LibraryBackupTests {
    private let fs = FileManager.default

    private func fixture(_ body: (URL, Library) throws -> Void) throws {
        let folder = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: folder) }
        let initial = try LibraryStore.create(at: folder.appending(path: "工作库"), name: "项目资料")
        try body(folder, initial)
    }

    @Test func snapshotPreservesStructureAndOnlyReferencedDataAndRestoresIndependently() throws {
        try fixture { parent, initial in
            let section = LibraryFolder(name: "项目")
            let child = LibraryFolder(name: "归档", parentID: section.id, profile: .init(summary: "背景材料"))
            var library = try LibraryStore.organize(.create(section), in: initial)
            library = try LibraryStore.organize(.create(child), in: library)
            let original = parent.appending(path: "资料.txt")
            let data = Data("两篇文档引用同一份原件".utf8)
            try data.write(to: original)
            let target = Document(title: "附录", body: "原文", folderID: child.id)
            let note = Document(title: "说明", body: "[[附录]]", folderID: child.id,
                                tags: ["定稿"], attributes: ["负责人": "小组"])
            library = try LibraryStore.save(target, in: library, importing: [original])
            library = try LibraryStore.save(note, in: library, importing: [original])
            library = try LibraryStore.organize(.orderDocuments(child.id, [note.id, target.id]), in: library)
            let privatePaths = [".local-settings", "\(Policy.originals)/未引用.txt"]
            for path in privatePaths { try data.write(to: library.root.appending(path: path)) }
            let url = parent.appending(path: "备份")
            let snapshot = try LibraryBackup.create(library, at: url, outside: [library.root])
            #expect(snapshot.library.root == BackupRecord.payload(in: url))
            #expect(snapshot.library.id == library.id)
            #expect(snapshot.library.revision == library.revision)
            #expect(snapshot.library.documents == library.documents)
            #expect(snapshot.library.folders == library.folders)
            for path in privatePaths {
                #expect(!fs.fileExists(atPath: snapshot.library.root.appending(path: path).path))
            }
            try fs.removeItem(at: original)
            try fs.removeItem(at: initial.root)
            let preview = try LibraryBackup.inspect(at: url)
            #expect(preview.created == snapshot.created)
            #expect(preview.id == snapshot.id)
            #expect(preview.usage.originalBytes == data.count)
            #expect(preview.usage.originals.count == 1)
            #expect(preview.usage.originals.first?.references == 2)
            #expect(preview.usage.schema == Policy.enrichedSchema)
            let restored = try preview.restore(at: parent.appending(path: "恢复"))
            #expect(restored.id != library.id)
            #expect(restored.revision != library.revision)
            let reopened = try LibraryStore.load(at: restored.root)
            #expect(reopened.id == restored.id)
            #expect(reopened.revision == restored.revision)
            #expect(reopened.name == library.name)
            #expect(reopened.folders == library.folders)
            #expect(reopened.documents == library.documents)
            #expect(reopened.documents.first { $0.id == note.id }?.references[target.title] == target.id)
            let source = try #require(reopened.documents.first?.sources.first)
            #expect(try Data(contentsOf: LibraryStore.sourceURL(source, in: reopened)) == data)
            let second = try preview.restore(at: parent.appending(path: "另一个副本"))
            #expect(second.id != restored.id)
            #expect(second.revision != restored.revision)
        }
    }

    @Test func inspectionIsReadOnlyAndEmptyOrOrganizedLibrariesKeepTheirSchema() throws {
        try fixture { parent, initial in
            let organized = try LibraryStore.organize(.create(.init(name: "空文件夹")), in: initial)
            let empty = try LibraryStore.create(at: parent.appending(path: "空库"), name: "空库")
            for library in [empty, organized] {
                let usage = try LibraryStore.usage(of: library)
                let url = parent.appending(path: library.name + "备份")
                let snapshot = try LibraryBackup.create(library, at: url)
                let metadata = url.appending(path: BackupRecord.metadataName)
                let index = snapshot.library.root.appending(path: Policy.manifest)
                let files = [metadata, index]
                let bytes = try files.map { try Data(contentsOf: $0) }
                let keys: Set<URLResourceKey> = [.contentModificationDateKey]
                let dates = try files.map { try $0.resourceValues(forKeys: keys).contentModificationDate }
                let preview = try LibraryBackup.inspect(at: url)
                let restored = try preview.restore(at: parent.appending(path: library.name + "恢复"))
                #expect(try LibraryStore.usage(of: restored).schema == usage.schema)
                #expect(restored.folders == library.folders)
                #expect(restored.documents.isEmpty)
                #expect(try files.map { try Data(contentsOf: $0) } == bytes)
                #expect(try files.map { try $0.resourceValues(forKeys: keys).contentModificationDate } == dates)
            }
        }
    }

    @Test func binaryImageSurvivesRestoreWithoutTextExtraction() throws {
        try fixture { parent, initial in
            let bytes = NSMutableData()
            let target = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
            let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(target))
            let file = parent.appending(path: "扫描件.png")
            try (bytes as Data).write(to: file)
            let library = try LibraryStore.importFiles([.init(url: file)], into: initial)
            let backup = try LibraryBackup.create(library, at: parent.appending(path: "备份"))
            #expect(backup.usage.schema == Policy.attachmentSchema)
            let restored = try LibraryBackup.inspect(at: backup.root).restore(at: parent.appending(path: "恢复"))
            let source = try #require(restored.documents.first?.sources.first)
            let copy = try LibraryStore.sourceURL(source, in: restored)
            #expect(try Data(contentsOf: copy) == bytes as Data)
            #expect(try LibraryStore.usage(of: restored).schema == Policy.attachmentSchema)
        }
    }

    @Test func privateFolderRecoveryIsNotAWholeLibraryEvenWithAValidChecksum() throws {
        try fixture { parent, initial in
            let item = LibraryFolder(name: "已删除")
            let library = try LibraryStore.organize(.create(item), in: initial)
            let root = parent.appending(path: "伪装的整库备份")
            try fs.createDirectory(at: root, withIntermediateDirectories: false)
            let payload = BackupRecord.payload(in: root)
            _ = try LibraryStore.removeFolder(item.id, from: library, backupAt: payload)
            let recovery = try LibraryStore.load(at: payload)
            let manifest = try Data(contentsOf: payload.appending(path: Policy.manifest))
            try BackupRecord(library: recovery, manifest: manifest).write(to: root)
            #expect(throws: Problem.self) { try LibraryBackup.inspect(at: root) }
            #expect(throws: Problem.self) { try LibraryBackup.create(recovery, at: parent.appending(path: "备份")) }
        }
    }

    @Test func corruptedOrMissingDataStopsPreviewAndPublication() throws {
        try fixture { parent, initial in
            let source = parent.appending(path: "原件.txt")
            try Data("基线".utf8).write(to: source)
            let library = try LibraryStore.save(.init(title: "记录", body: "正文"), in: initial, importing: [source])
            let backup = try LibraryBackup.create(library, at: parent.appending(path: "备份"))
            let root = backup.library.root
            let index = root.appending(path: Policy.manifest)
            var manifest = try LibraryFormat.Manifest.validated(Data(contentsOf: index))
            let page = try #require(manifest.documents.first)
            let original = try #require(page.sources.first)
            let destination = parent.appending(path: "恢复")
            let before = try fs.contentsOfDirectory(atPath: parent.path).sorted()
            for path in [page.path, original.path] {
                let file = root.appending(path: path)
                let data = try Data(contentsOf: file)
                var corrupt = data
                corrupt[0] ^= 1
                try corrupt.write(to: file)
                #expect(throws: (any Error).self) { try LibraryBackup.inspect(at: backup.root) }
                #expect(throws: (any Error).self) { try backup.restore(at: destination) }
                try fs.removeItem(at: file)
                #expect(throws: (any Error).self) { try LibraryBackup.inspect(at: backup.root) }
                try data.write(to: file)
            }
            manifest.name = "未经校验的改名"
            try manifest.encoded().write(to: index, options: .atomic)
            #expect(try LibraryStore.load(at: root).name == manifest.name)
            #expect(throws: Problem.self) { try LibraryBackup.inspect(at: backup.root) }
            #expect(throws: Problem.self) { try backup.restore(at: destination) }
            #expect(try fs.contentsOfDirectory(atPath: parent.path).sorted() == before)
        }
    }

    @Test func rejectsMissingOversizedUnsupportedAndNoncanonicalRecords() throws {
        try fixture { parent, initial in
            let backup = try LibraryBackup.create(initial, at: parent.appending(path: "备份"))
            let file = backup.root.appending(path: BackupRecord.metadataName)
            let bytes = try Data(contentsOf: file)
            let text = String(decoding: bytes, as: UTF8.self)
            let future = text.replacingOccurrences(of: #""schema":1"#, with: #""schema":99"#)
            let changed = text.replacingOccurrences(of: backup.id.uuidString, with: UUID().uuidString)
            #expect(future != text && changed != text)
            for bad in [Data(), Data(repeating: 0, count: BackupRecord.byteLimit + 1), bytes + Data(" ".utf8),
                        Data(future.utf8), Data(changed.utf8), Data("{}".utf8)] {
                try bad.write(to: file)
                #expect(throws: Problem.self) { try LibraryBackup.inspect(at: backup.root) }
            }
            try fs.removeItem(at: file)
            #expect(throws: Problem.self) { try LibraryBackup.inspect(at: backup.root) }
            #expect(throws: Problem.self) { try LibraryBackup.inspect(at: backup.library.root) }
        }
    }

    @Test func rejectsLinkedRootPayloadMetadataAndManifest() throws {
        try fixture { parent, initial in
            let backup = try LibraryBackup.create(initial, at: parent.appending(path: "备份"))
            let alternate = parent.appending(path: "链接目标")
            let metadata = backup.root.appending(path: BackupRecord.metadataName)
            let index = backup.library.root.appending(path: Policy.manifest)
            for file in [metadata, index] {
                try fs.linkItem(at: file, to: alternate)
                #expect(throws: (any Error).self) { try LibraryBackup.inspect(at: backup.root) }
                try fs.removeItem(at: alternate)
            }
            for file in [metadata, index, backup.library.root, backup.root] {
                try fs.moveItem(at: file, to: alternate)
                try fs.createSymbolicLink(at: file, withDestinationURL: alternate)
                #expect(throws: (any Error).self) { try LibraryBackup.inspect(at: backup.root) }
                try fs.removeItem(at: file)
                try fs.moveItem(at: alternate, to: file)
            }
            #expect(try LibraryBackup.inspect(at: backup.root).id == backup.id)
        }
    }

    @Test func stalePreviewCannotRestoreAnotherValidSnapshotOfSameRevision() throws {
        try fixture { parent, initial in
            let first = try LibraryBackup.create(initial, at: parent.appending(path: "甲"))
            let second = try LibraryBackup.create(initial, at: parent.appending(path: "乙"))
            try fs.moveItem(at: first.root, to: parent.appending(path: "原甲"))
            try fs.moveItem(at: second.root, to: first.root)
            let current = try LibraryBackup.inspect(at: first.root)
            #expect(current.id == second.id && current.id != first.id)
            let copy = parent.appending(path: "恢复")
            #expect(throws: Problem.self) { try first.restore(at: copy) }
            #expect(!fs.fileExists(atPath: copy.path))
            #expect(try current.restore(at: copy).id != initial.id)
        }
    }

    @Test func creationAndRestoreBindToTheParentSeenInPreview() throws {
        try fixture { parent, initial in
            let target = parent.appending(path: "目标")
            try fs.createDirectory(at: target, withIntermediateDirectories: false)
            let url = target.appending(path: "备份")
            let usage = try LibraryStore.usage(of: initial)
            let planned = try LibraryBackup.destination(for: usage, documents: initial.documents.count,
                                                        at: url, outside: [initial.root])
            let backup = try LibraryBackup.create(initial, at: parent.appending(path: "独立备份"))
            let copy = target.appending(path: "恢复")
            let restore = try LibraryBackup.destination(for: backup.usage, documents: backup.library.documents.count,
                                                        at: copy, outside: [backup.root])
            let old = parent.appending(path: "旧目录")
            try fs.moveItem(at: target, to: old)
            try fs.createDirectory(at: target, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try LibraryBackup.create(initial, at: url, expected: planned) }
            #expect(throws: Problem.self) { try backup.restore(at: copy, expected: restore) }
            #expect(try fs.contentsOfDirectory(atPath: target.path).isEmpty)
            #expect(try fs.contentsOfDirectory(atPath: old.path).isEmpty)
            try fs.removeItem(at: target)
            try fs.moveItem(at: old, to: target)
            #expect(try LibraryBackup.create(initial, at: url, expected: planned).library.id == initial.id)
            #expect(try backup.restore(at: copy, expected: restore).id != initial.id)
        }
    }

    @Test func invalidUsageStaleSourceAndUnsafeDestinationsCannotPublish() throws {
        try fixture { parent, initial in
            let working = try LibraryStore.save(.init(title: "文档", body: "内容"), in: initial)
            let url = parent.appending(path: "备份")
            #expect(throws: Problem.self) { try LibraryBackup.create(initial, at: url) }
            #expect(throws: Problem.self) { try LibraryBackup.create(working, at: working.root.appending(path: "嵌套")) }
            let usage = try LibraryStore.usage(of: working)
            var invalid = usage
            invalid.markdownBytes = Int.max
            invalid.originalBytes = Int.max
            for (amount, documents) in [(invalid, 1), (usage, Int.max), (usage, -1)] {
                #expect(throws: Problem.self) {
                    try LibraryBackup.destination(for: amount, documents: documents, at: url, outside: [working.root])
                }
            }
            #expect(!fs.fileExists(atPath: url.path))
            let backup = try LibraryBackup.create(working, at: url)
            #expect(throws: Problem.self) { try LibraryBackup.create(working, at: url) }
            #expect(throws: Problem.self) { try backup.restore(at: initial.root) }
            #expect(throws: Problem.self) { try backup.restore(at: backup.root.appending(path: "恢复")) }
            #expect(try LibraryStore.load(at: initial.root).revision == working.revision)
            #expect(try LibraryBackup.inspect(at: url).id == backup.id)
        }
    }
}
