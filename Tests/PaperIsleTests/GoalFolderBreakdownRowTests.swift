import Foundation
import Testing
@testable import PaperIsle

struct GoalFolderBreakdownRowTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GoalFolder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func scanFiltersSortsAndExcludes() throws {
        let fm = FileManager.default
        let root = try makeTempDir()
        defer { try? fm.removeItem(at: root) }
        for name in ["Item 10", "Item 2", "Item 1", ".hidden", "Item 1/Nested"] {
            try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: root.appendingPathComponent("file.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("Item 1"))
        let rows = try GoalFolderBreakdownRow.scan(root, excluding: ["Item 2"], week: 3)
        #expect(rows.map(\.title) == ["Item 1", "Item 2", "Item 10"])
        #expect(rows.map(\.id) == rows.map(\.title))
        #expect(rows.map(\.selected) == [true, false, true])
        #expect(rows.map(\.week) == [3, 3, 3])
    }

    @Test func scanRejectsInvalidInputsWithoutPath() throws {
        let fm = FileManager.default
        let root = try makeTempDir()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        let link = root.appendingPathComponent("link")
        let empty = root.appendingPathComponent("empty")
        let badTitle = root.appendingPathComponent("badTitle")
        try Data("x".utf8).write(to: file)
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        try fm.createDirectory(at: badTitle.appendingPathComponent("a\nb"), withIntermediateDirectories: true)
        let remote = try #require(URL(string: "https://example.com"))
        for bad in [empty, file, link, badTitle, remote] {
            let error = #expect(throws: (any Error).self) {
                try GoalFolderBreakdownRow.scan(bad, excluding: [], week: 1)
            }
            #expect(error.map { !String(describing: $0).contains(root.lastPathComponent) } == true)
        }
    }

    @Test func distributeBalancesAndGuardsRange() {
        var rows = (1...6).map { GoalFolderBreakdownRow(title: "Item \($0)", selected: $0 != 4, week: 1) }
        GoalFolderBreakdownRow.distribute(&rows, start: 4, end: 2)
        GoalFolderBreakdownRow.distribute(&rows, start: 0, end: 2)
        #expect(rows.map(\.week) == [1, 1, 1, 1, 1, 1])
        GoalFolderBreakdownRow.distribute(&rows, start: 2, end: 4)
        #expect(rows.map(\.week) == [2, 2, 3, 1, 3, 4])
        var two = (1...2).map { GoalFolderBreakdownRow(title: "Item \($0)", selected: true, week: 1) }
        GoalFolderBreakdownRow.distribute(&two, start: 1, end: 4)
        #expect(two.map(\.week) == [1, 2])
    }
}
