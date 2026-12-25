import Foundation
import Darwin
import Testing
import IsleCore
@testable import IsleStorage

struct BackupDestinationTests {
    private struct Fixture {
        let manager = FileManager.default
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var source: URL { home.appending(path: "来源") }
        var parent: URL { home.appending(path: "目的") }
        var target: URL { parent.appending(path: "新位置") }
        init() throws {
            try manager.createDirectory(at: home, withIntermediateDirectories: false)
            try manager.createDirectory(at: source, withIntermediateDirectories: false)
            try manager.createDirectory(at: parent, withIntermediateDirectories: false)
        }
        func cleanup() { try? manager.removeItem(at: home) }
        func destination(_ path: URL? = nil, bytes: Int = Policy.mebibyte,
                         files: Int = 4) throws -> BackupDestination {
            try BackupDestination(at: path ?? target, outside: [source, source], payloadBytes: bytes, fileCount: files)
        }
        func children() throws -> [String] { try manager.contentsOfDirectory(atPath: parent.path) }
    }

    @Test func preflightDoesNotCreateFilesAndPublicationIsExclusive() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let destination = try f.destination()
        try destination.revalidate()
        #expect(destination.requiredBytes > Policy.mebibyte)
        #expect(destination.availableBytes >= destination.requiredBytes)
        #expect(try f.children().isEmpty)
        let payload = Data("完整".utf8)
        try destination.publish { stage in
            #expect(!f.manager.fileExists(atPath: f.target.path))
            #expect(stage.deletingLastPathComponent().path == f.parent.path)
            #expect(stage.lastPathComponent.hasPrefix("."))
            #expect(try f.manager.contentsOfDirectory(atPath: stage.path).isEmpty)
            try payload.write(to: stage.appending(path: "记录"))
        }
        #expect(try f.children() == [f.target.lastPathComponent])
        #expect(try Data(contentsOf: f.target.appending(path: "记录")) == payload)
        #expect(throws: Problem.self) { try destination.revalidate() }
        #expect(throws: Problem.self) { try destination.publish { _ in Issue.record("目标已存在，不得调用写入器") } }
        #expect(throws: Problem.self) { try f.destination() }
    }

    @Test func rejectsInvalidLocationsAndUntrustedLinks() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let alias = f.home.appending(path: "快捷路径")
        try f.manager.createSymbolicLink(at: alias, withDestinationURL: f.parent)
        let dangling = f.parent.appending(path: "失效")
        try f.manager.createSymbolicLink(at: dangling, withDestinationURL: f.target)
        let paths = [
            try #require(URL(string: "https://example.invalid/new")),
            try #require(URL(string: "file://remote/tmp/data")),
            try #require(URL(string: "file:///tmp/invalid%2Fname")),
            try #require(URL(string: "file:///tmp/invalid%00name")),
            try #require(URL(string: "file:///tmp/%2e%2E/tmp/escaped")),
            try #require(URL(string: "file:///tmp/name?x=1")),
            try #require(URL(string: "file:///tmp/name#hash")),
            URL(fileURLWithPath: "/"),
            f.parent.appending(path: "控制\n字符"), f.parent.appending(path: "  "),
            f.parent.appending(path: String(repeating: "a", count: Int(NAME_MAX) + 1)),
            f.source.appending(path: "包含在源库中"), f.target.appending(path: "父目录缺失"),
            alias.appending(path: "新位置"), alias, dangling
        ]
        for path in paths {
            #expect(throws: Problem.self) { try f.destination(path) }
        }
        #expect(throws: Problem.self) { try BackupDestination.validateDirectory(alias) }
        #expect(throws: Problem.self) { try BackupDestination.validateDirectory(dangling) }
        try BackupDestination.validateDirectory(f.parent)
        try BackupDestination.validateDirectory(URL(fileURLWithPath: "/tmp"))
        #expect(try f.children() == [dangling.lastPathComponent])
    }

    @Test func boundsAndFreeSpaceAreCheckedWithoutFillingTheDisk() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for invalid in [Int.min, -1, 0, Int.max] {
            #expect(throws: Problem.self) { try f.destination(bytes: invalid) }
            #expect(throws: Problem.self) { try f.destination(files: invalid) }
        }
        let required = try f.destination().requiredBytes
        try BackupDestination.requireSpace(available: required, required: required)
        #expect(throws: Problem.self) { try BackupDestination.requireSpace(available: required - 1, required: required) }
        #expect(throws: Problem.self) { try BackupDestination.requireSpace(available: -1, required: required) }
        #expect(try f.children().isEmpty)
    }

    @Test func excludedRootsMustBeReachableDirectoriesAndMayRepeat() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let item = f.home.appending(path: "普通文件")
        try Data("数据".utf8).write(to: item)
        for roots in [[], [item], [f.target], [f.source, f.parent]] {
            #expect(throws: Problem.self) {
                try BackupDestination(at: f.target, outside: roots, payloadBytes: Policy.mebibyte, fileCount: 1)
            }
        }
        let plan = try f.destination()
        try f.manager.moveItem(at: f.source, to: f.home.appending(path: "已断开"))
        #expect(throws: Problem.self) { try plan.revalidate() }
        #expect(try f.children().isEmpty)
    }

    @Test func competingDirectoryIsNeverReplaced() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let plan = try f.destination()
        let marker = Data("已存在".utf8)
        let prior = f.target.appending(path: "原记录")
        #expect(throws: Problem.self) {
            try plan.publish { stage in
                try Data("新记录".utf8).write(to: stage.appending(path: "原记录"))
                try f.manager.createDirectory(at: f.target, withIntermediateDirectories: false)
                try marker.write(to: prior)
            }
        }
        #expect(try Data(contentsOf: prior) == marker)
        #expect(try f.children() == [f.target.lastPathComponent])
    }

    @Test func cancellationRemovesPrivatePartialFilesAndNeverFollowsLinks() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let important = f.source.appending(path: "保留")
        let content = Data("不修改原件".utf8)
        try content.write(to: important)
        let plan = try f.destination()
        #expect(throws: CancellationError.self) {
            try plan.publish { stage in
                let inner = stage.appending(path: "层级")
                try f.manager.createDirectory(at: inner, withIntermediateDirectories: false)
                try Data("临时内容".utf8).write(to: inner.appending(path: "部分记录"))
                try f.manager.createSymbolicLink(at: inner.appending(path: "外部链接"), withDestinationURL: f.source)
                throw CancellationError()
            }
        }
        #expect(try Data(contentsOf: important) == content)
        #expect(try f.children().isEmpty)
    }

    @Test func doesNotPublishOrDeleteReplacedStage() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let plan = try f.destination()
        let moved = f.home.appending(path: "改名")
        let marker = Data("外部".utf8)
        #expect(throws: Problem.self) {
            try plan.publish { stage in
                try f.manager.moveItem(at: stage, to: moved)
                try f.manager.createDirectory(at: stage, withIntermediateDirectories: false)
                try marker.write(to: stage.appending(path: "保留"))
            }
        }
        let replacement = try #require(f.children().first)
        #expect(try Data(contentsOf: f.parent.appending(path: replacement).appending(path: "保留")) == marker)
        #expect(!f.manager.fileExists(atPath: f.target.path))
    }

    @Test func replacedParentCannotRedirectPublicationOrCleanup() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let plan = try f.destination()
        let moved = f.home.appending(path: "改名")
        let privateItem = f.source.appending(path: "保留")
        let marker = Data("已有内容".utf8)
        try marker.write(to: privateItem)
        #expect(throws: Problem.self) {
            try plan.publish { stage in
                try Data("临时".utf8).write(to: stage.appending(path: "部分记录"))
                try f.manager.moveItem(at: f.parent, to: moved)
                try f.manager.createSymbolicLink(at: f.parent, withDestinationURL: f.source)
            }
        }
        #expect(try Data(contentsOf: privateItem) == marker)
        #expect(try f.manager.contentsOfDirectory(atPath: moved.path).isEmpty)
        #expect(!f.manager.fileExists(atPath: f.target.path))
    }

    @Test func movedParentAndNewProtectedAncestorsInvalidateThePreview() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let old = try f.destination()
        try f.manager.moveItem(at: f.parent, to: f.home.appending(path: "旧目录"))
        try f.manager.createDirectory(at: f.parent, withIntermediateDirectories: false)
        #expect(throws: Problem.self) { try old.revalidate() }
        #expect(throws: Problem.self) { try old.publish { _ in Issue.record("父目录已变更") } }
        for name in [Policy.manifest, BackupRecord.metadataName] {
            let plan = try f.destination()
            let meta = f.home.appending(path: name)
            try Data("模拟未挂载库".utf8).write(to: meta)
            #expect(throws: Problem.self) { try plan.revalidate() }
            #expect(throws: Problem.self) { try f.destination() }
            try f.manager.removeItem(at: meta)
        }
        #expect(try f.children().isEmpty)
    }

    @Test func recomputingTheEstimateCannotChangeTheConfirmedLocation() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let confirmed = try f.destination()
        let revised = try f.destination(files: 8)
        try revised.verifySameLocation(as: confirmed)
        let renamed = try f.destination(f.parent.appending(path: "另一个名称"))
        #expect(throws: Problem.self) { try renamed.verifySameLocation(as: confirmed) }
        try f.manager.moveItem(at: f.parent, to: f.home.appending(path: "旧目录"))
        try f.manager.createDirectory(at: f.parent, withIntermediateDirectories: false)
        let replaced = try f.destination()
        #expect(replaced.url == confirmed.url)
        #expect(throws: Problem.self) { try replaced.verifySameLocation(as: confirmed) }
        #expect(try f.children().isEmpty)
    }
}
