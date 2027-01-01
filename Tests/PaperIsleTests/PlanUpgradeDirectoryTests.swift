import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("计划升级备份的目录归属")
struct PlanUpgradeDirectoryTests {
    private enum Sample {
        static let task = "整理读书笔记"
    }

    @Test("锁定后原路径指向新目录时拒绝升级，恢复旧目录后可重试")
    func replacementDuringCommit() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let moved = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer {
            try? files.removeItem(at: home)
            try? files.removeItem(at: moved)
        }

        let store = PlanStore(home: home)
        let original = PlanItem(title: Sample.task)
        try store.save(original, replacing: nil)
        let baseline = try Data(contentsOf: home.appending(path: PlanArchivePolicy.file))
        let version = store.generation
        var updated = original
        updated.estimatedMinutes = PlanCapacitySettings.estimatedRange.lowerBound
        do {
            try store.save(updated, replacing: original) {
                try files.moveItem(at: home, to: moved)
                try files.createDirectory(at: home, withIntermediateDirectories: false)
            }
            Issue.record("目录被替换后计划升级仍然成功")
        } catch let error as Problem {
            #expect(error.message == PlanUpgradeBackup.unavailable.message)
        }

        #expect(store.generation == version && store.items == [original])
        #expect(try Data(contentsOf: moved.appending(path: PlanArchivePolicy.file)) == baseline)
        #expect(!files.fileExists(atPath: moved.appending(path: PlanUpgradeBackup.file).path))
        let replacementContents = try files.contentsOfDirectory(atPath: home.path)
        try #require(replacementContents.isEmpty)

        try files.removeItem(at: home)
        try files.moveItem(at: moved, to: home)
        try store.save(updated, replacing: original)
        #expect(try Data(contentsOf: home.appending(path: PlanUpgradeBackup.file)) == baseline)
        #expect(PlanStore(home: home).items == [updated])
    }
}
