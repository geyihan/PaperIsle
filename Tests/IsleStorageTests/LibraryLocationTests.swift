import Darwin
import Foundation
import IsleCore
import IsleStorage
import Testing

@Suite("知识库位置与历史清理边界")
struct LibraryLocationTests {
    private enum Fixture {
        static let record = "version.json"
        static let unknown = "保留.txt"
        static let contents = Data("其他文件".utf8)
        static let title = "测试"
        static let body = "示例正文"
    }

    @Test("只有确实缺少标记时才允许按普通目录处理")
    func markerDoesNotFollowLinksOrTreatErrorsAsAbsence() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }

        let marker = root.appending(path: Policy.manifest)
        let missing = root.appending(path: Fixture.unknown)
        #expect(LibraryLocation.marker(in: fd) == .absent)
        #expect(LibraryLocation.manifestIsMissing(at: root))
        #expect(LibraryLocation.isReservedFile(marker))
        #expect(!LibraryLocation.isReservedFile(missing))
        try fs.createSymbolicLink(at: marker, withDestinationURL: missing)
        #expect(LibraryLocation.marker(in: fd) == .present)
        #expect(!LibraryLocation.manifestIsMissing(at: root))
        #expect(LibraryLocation.marker(in: -1) == .unreadable)
    }

    @Test("仅允许清理已核对位置且没有额外文件的单文档历史")
    func archivePreservesUnexpectedFiles() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fs.removeItem(at: root) }
        let document = Document(title: Fixture.title, body: Fixture.body)
        let archive = try LibraryStore.save(document, in: LibraryStore.create(at: root, name: Fixture.title))
        func matches(_ url: URL) throws -> Bool {
            try LibraryLocation.matchesArchive(at: url, library: archive, record: Fixture.record)
        }

        #expect(try matches(root))
        #expect(try !matches(root.deletingLastPathComponent()))
        let other = root.appending(path: Fixture.unknown)
        try Fixture.contents.write(to: other)
        #expect(try !matches(root))
        #expect(try Data(contentsOf: other) == Fixture.contents)
    }
}
