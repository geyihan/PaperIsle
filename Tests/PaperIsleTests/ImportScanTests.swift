import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct ImportScanTests {
    private func fixture(_ body: (URL) throws -> Void) throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try body(temporary)
    }

    private func write(_ value: String, _ url: URL) throws {
        try Data(value.utf8).write(to: url)
    }

    @Test func hierarchyAndSelectionReachStore() throws {
        try fixture { root in
            let collection = root.appending(path: "研发文档", directoryHint: .isDirectory)
            let child = collection.appending(path: "第一次交接", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            let note = child.appending(path: "记录.MD")
            try write("交接清单", note)
            try write("产品信息", collection.appending(path: "简报.txt"))
            try write("忽略", collection.appending(path: "忽略.unsupported"))
            let scan = try ImportScan.scan([note, collection])
            #expect(scan.files.count == 2)
            #expect(scan.skips[.duplicate] == 1)
            #expect(scan.skips[.unsupported] == 1)
            #expect(scan.hasHierarchy)
            let chosen = try #require(scan.files.first { $0.file.url.lastPathComponent == "记录.MD" })
            #expect(chosen.file.folders == ["研发文档", "第一次交接"])
            #expect(chosen.bytes == "交接清单".utf8.count)
            let library = try LibraryStore.create(at: root.appending(path: "库"), name: "接收端")
            let updated = try LibraryStore.importFiles([chosen.file], into: library, folderID: nil, tags: ["交付"])
            #expect(updated.documents.count == 1)
            #expect(updated.folders.count == 2)
            #expect(updated.documents.first?.folderID == updated.folders.first { $0.name == "第一次交接" }?.id)
            #expect(updated.documents.first?.tags == ["交付"])
            let flat = try LibraryStore.importFiles([ImportFile(url: chosen.id)], into: updated, folderID: nil, tags: [])
            #expect(flat.documents.count == 2)
            #expect(flat.documents.first?.folderID == nil)
        }
    }

    @Test func neverDescendsIntoLinksHiddenDirectoriesBundlesOrKnowledgeLibraries() throws {
        try fixture { root in
            let fs = FileManager.default
            let collection = root.appending(path: "资料", directoryHint: .isDirectory)
            let outside = root.appending(path: "原件", directoryHint: .isDirectory)
            let hidden = collection.appending(path: ".隐藏", directoryHint: .isDirectory)
            let package = collection.appending(path: "示例.app", directoryHint: .isDirectory)
            let managed = collection.appending(path: "同事分享", directoryHint: .isDirectory)
            let wiki = managed.appending(path: "Wiki", directoryHint: .isDirectory)
            for folder in [outside, hidden, package, wiki] {
                try fs.createDirectory(at: folder, withIntermediateDirectories: true)
                try write("不应出现", folder.appending(path: "正文.md"))
            }
            try write("无效的清单也要避开", managed.appending(path: Policy.manifest))
            let alias = collection.appending(path: "软链", directoryHint: .isDirectory)
            try fs.createSymbolicLink(at: alias, withDestinationURL: outside)
            try fs.createSymbolicLink(at: collection.appending(path: "链接.md"), withDestinationURL: outside.appending(path: "正文.md"))
            try write("允许读取", collection.appending(path: "资料来源.txt"))
            let scan = try ImportScan.scan([collection])
            #expect(scan.files.map(\.path) == ["资料/资料来源.txt"])
            #expect(scan.skips[.linked] == 2)
            #expect(scan.skips[.package] == 1)
            #expect(scan.skips[.managed] == 1)
            #expect(scan.skips[.hidden] == 1)
            let explicit = try ImportScan.scan([alias, package, wiki].map { $0.appending(path: "正文.md") })
            #expect(explicit.files.isEmpty)
            #expect(explicit.skipped == 3)
        }
    }

    @Test func validateBeforePreviewAndRejectUnboundedInput() throws {
        let remote = try #require(URL(string: "https://invalid.example/file.md"))
        #expect(throws: Problem.self) { try ImportScan.scan([]) }
        #expect(throws: Problem.self) { try ImportScan.scan([remote]) }
        #expect(throws: Problem.self) { try ImportScan.scan([URL(fileURLWithPath: "/")]) }
        try fixture { root in
            try write("", root.appending(path: "空.txt"))
            try write("伪装的文档", root.appending(path: "不是PDF.pdf"))
            try Data([0xFF, 0xFE]).write(to: root.appending(path: "乱码.md"))
            try write("有效资料", root.appending(path: "记录.markdown"))
            let scan = try ImportScan.scan([root])
            #expect(scan.files.count == 1)
            #expect(scan.skips[.invalid] == 3)
            #expect(throws: Problem.self) { try ImportScan.scan(Array(repeating: root, count: Policy.maxBatchFiles + 1)) }
            for index in 0..<Policy.maxBatchFiles { try write("资料", root.appending(path: "\(index).txt")) }
            #expect(throws: Problem.self) { try ImportScan.scan([root]) }
        }
    }

    @Test func deepPhysicalFolderImportsBelowDeepLogicalDestination() throws {
        try fixture { root in
            let names = (1...40).map { "d\($0)" }
            let top = root.appending(path: names[0], directoryHint: .isDirectory)
            let bottom = names.dropFirst().reduce(top) { $0.appending(path: $1, directoryHint: .isDirectory) }
            try FileManager.default.createDirectory(at: bottom, withIntermediateDirectories: true)
            let note = bottom.appending(path: "交接.txt")
            try write("完整目录", note)
            try FileManager.default.createSymbolicLink(at: bottom.appending(path: "回到上级"), withDestinationURL: top)
            let scan = try ImportScan.scan([top])
            #expect(scan.files.count == 1)
            #expect(scan.skips[.linked] == 1)
            let selected = try #require(scan.files.first)
            #expect(selected.file.folders == names)
            let library = try LibraryStore.create(at: root.appending(path: "接收端"), name: "接收端")
            let target = (1...12).map { "第\($0)组" }
            let seed = ImportFile(url: note, folders: target)
            let populated = try LibraryStore.importFiles([seed], into: library, folderID: nil, tags: [])
            let parent = try #require(populated.documents.first?.folderID)
            #expect(ImportScan.hierarchyIssue(scan.files, in: populated, parent: parent) == nil)
            let imported = try LibraryStore.importFiles([selected.file], into: populated, folderID: parent, tags: [])
            let loaded = try LibraryStore.load(at: imported.root)
            #expect(loaded.documents.count == 2)
            #expect(loaded.folders.count == target.count + names.count)
            let leaf = try #require(loaded.documents.first { $0.folderID != parent }?.folderID)
            #expect(loaded.folderPath(leaf) == (target + names).joined(separator: " / "))
        }
    }

    @Test func hierarchyValidationRejectsStaleCyclesAndBadNames() throws {
        try fixture { root in
            let folder = LibraryFolder(name: "目标")
            let library = Library(id: UUID(), name: "示例", revision: UUID(), root: root, documents: [], folders: [folder])
            let pieces = (1...16).map { "第\($0)层" }
            let url = root.appending(path: "文本.txt")
            let candidate = ImportScan.Candidate(file: ImportFile(url: url, folders: pieces), bytes: 4)
            #expect(ImportScan.hierarchyIssue([candidate], in: library, parent: nil) == nil)
            #expect(ImportScan.hierarchyIssue([candidate], in: library, parent: folder.id) == nil)
            #expect(ImportScan.hierarchyIssue([candidate], in: library, parent: UUID()) != nil)
            let flat = ImportScan.Candidate(file: ImportFile(url: url), bytes: 4)
            #expect(ImportScan.hierarchyIssue([flat], in: library, parent: folder.id) == nil)
            let invalid = ImportScan.Candidate(file: ImportFile(url: url, folders: pieces + [".."]), bytes: 4)
            #expect(ImportScan.hierarchyIssue([invalid], in: library, parent: folder.id) != nil)
            var cyclic = folder
            let child = LibraryFolder(name: "下级", parentID: cyclic.id)
            cyclic.parentID = child.id
            for folders in [[cyclic], [cyclic, child], [folder, folder]] {
                let malformed = Library(id: library.id, name: library.name, revision: library.revision, root: root,
                                        documents: [], folders: folders)
                #expect(ImportScan.hierarchyIssue([candidate], in: malformed, parent: folder.id) != nil)
            }
        }
    }
}
