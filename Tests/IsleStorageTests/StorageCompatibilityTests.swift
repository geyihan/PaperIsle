import CryptoKit
import Foundation
import IsleCore
import IsleStorage
import Testing

@Suite
struct StorageCompatibilityTests {
    private enum Fixture {
        static let schema = 1
        static let libraryName = "Legacy"
        static let title = "Legacy"
        static let body = "旧版中文正文内容。"
        static let updatedBody = "更新后的中文正文内容。"
        static let modified = 0
        static let wikiDirectory = "Wiki"
        static let sourcesDirectory = "Sources"
        static let manifestFile = "paperisle.json"
    }

    @Test
    func legacySchema1LibraryOpensAndEdits() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appending(
            path: "StorageCompatibilityTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? fileManager.removeItem(at: root)
        }

        let wikiDirectory = root.appending(path: Fixture.wikiDirectory, directoryHint: .isDirectory)
        let sourcesDirectory = root.appending(path: Fixture.sourcesDirectory, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: wikiDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: sourcesDirectory, withIntermediateDirectories: true)

        let libraryID = UUID()
        let initialRevision = UUID()
        let documentID = UUID()
        let versionID = UUID()

        let pageURL = wikiDirectory.appending(
            path: "\(Fixture.title)-\(versionID.uuidString).md",
            directoryHint: .notDirectory
        )
        let pageData = Data("# \(Fixture.title)\n\n\(Fixture.body)\n".utf8)
        try pageData.write(to: pageURL)

        let digest = SHA256.hash(data: pageData)
            .map { String(format: "%02x", $0) }
            .joined()

        let manifest: [String: Any] = [
            "schema": Fixture.schema,
            "id": libraryID.uuidString,
            "name": Fixture.libraryName,
            "revision": initialRevision.uuidString,
            "documents": [
                [
                    "id": documentID.uuidString,
                    "title": Fixture.title,
                    "modified": Fixture.modified,
                    "version": versionID.uuidString,
                    "digest": digest,
                    "bodyBytes": Fixture.body.utf8.count,
                    "sources": [String]()
                ]
            ]
        ]
        let manifestURL = root.appending(path: Fixture.manifestFile, directoryHint: .notDirectory)
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try manifestData.write(to: manifestURL)

        let reader: any LibraryReading.Type = LibraryStore.self
        let writer: any DocumentWriting.Type = LibraryStore.self

        let book = try reader.load(at: root)
        #expect(book.id == libraryID)
        #expect(book.revision == initialRevision)
        #expect(!book.hierarchical)
        #expect(book.documents.count == 1)

        var document = try #require(book.documents.first)
        #expect(document.id == documentID)
        #expect(document.body == Fixture.body)
        #expect(try Data(contentsOf: manifestURL) == manifestData)
        #expect(try Data(contentsOf: pageURL) == pageData)

        document.body = Fixture.updatedBody
        _ = try writer.save(
            document,
            in: book,
            importing: [],
            removing: [],
            links: .automatic,
            images: [],
            imagePolicy: .move
        )

        let reopened = try reader.load(at: root)
        #expect(reopened.id == libraryID)
        #expect(reopened.revision != initialRevision)
        #expect(!reopened.hierarchical)
        #expect(reopened.documents.count == 1)

        let savedDocument = try #require(reopened.documents.first)
        #expect(savedDocument.id == documentID)
        #expect(savedDocument.body == Fixture.updatedBody)
    }
}
