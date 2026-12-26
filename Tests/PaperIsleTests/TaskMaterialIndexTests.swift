import Foundation
import Testing
@testable import PaperIsle

private enum ScaleTestConfig {
    static let taskCount = 10_000
    static let libraryCount = 2
    static let documentsPerLibrary = 100
    static let materialsPerTask = 2
    static let missingStride = 10
}

@Suite("TaskMaterialIndex")
struct TaskMaterialIndexTests {
    @Test("空输入与未知查询返回空数组")
    func emptyAndUnknownLookups() {
        let index = TaskMaterialIndex(items: [])
        let unknownKey = EntryKey(library: UUID(), document: UUID())

        #expect(index.tasks(for: unknownKey).isEmpty)
        #expect(index.documents(for: UUID()).isEmpty)
    }

    @Test("跨库同文档 UUID 互不冲突并保持文档顺序")
    func crossLibrarySameDocumentUUID() {
        let sharedDocumentID = UUID()
        let libraryA = UUID()
        let libraryB = UUID()
        let keyA = EntryKey(library: libraryA, document: sharedDocumentID)
        let keyB = EntryKey(library: libraryB, document: sharedDocumentID)

        var taskA = PlanItem(title: "库 A 任务")
        taskA.key = keyA

        var taskB = PlanItem(title: "库 B 任务")
        taskB.key = keyB

        var crossLibraryTask = PlanItem(title: "跨库关联任务")
        crossLibraryTask.key = keyA
        crossLibraryTask.materials = [TaskMaterial(key: keyB, anchor: nil)]

        let index = TaskMaterialIndex(items: [taskA, taskB, crossLibraryTask])

        #expect(index.tasks(for: keyA) == [taskA.id, crossLibraryTask.id])
        #expect(index.tasks(for: keyB) == [taskB.id, crossLibraryTask.id])
        #expect(index.documents(for: taskA.id) == [keyA])
        #expect(index.documents(for: taskB.id) == [keyB])
        #expect(index.documents(for: crossLibraryTask.id) == [keyA, keyB])
    }

    @Test("重复任务仅索引首次出现并保持任务顺序与文档顺序")
    func duplicateTaskUsesFirstOccurrence() {
        let library = UUID()
        let primaryKey = EntryKey(library: library, document: UUID())
        let materialKey1 = EntryKey(library: library, document: UUID())
        let materialKey2 = EntryKey(library: library, document: UUID())
        let duplicateOnlyKey = EntryKey(library: library, document: UUID())

        var first = PlanItem(title: "首条任务")
        first.key = primaryKey
        first.materials = [
            TaskMaterial(key: materialKey1, anchor: nil),
            TaskMaterial(key: materialKey2, anchor: nil)
        ]

        var middle = PlanItem(title: "中间任务")
        middle.key = primaryKey

        var duplicate = first
        duplicate.key = duplicateOnlyKey
        duplicate.materials = nil

        let index = TaskMaterialIndex(items: [first, middle, duplicate])

        #expect(index.documents(for: first.id) == [primaryKey, materialKey1, materialKey2])
        #expect(index.tasks(for: primaryKey) == [first.id, middle.id])
        #expect(index.tasks(for: materialKey1) == [first.id])
        #expect(index.tasks(for: materialKey2) == [first.id])
        #expect(index.tasks(for: duplicateOnlyKey).isEmpty)
    }

    @Test("首次出现无关联任务时跳过且忽略后续重复 UUID")
    func unlinkedFirstOccurrenceIsSkippedAndBlocksDuplicate() {
        let key = EntryKey(library: UUID(), document: UUID())

        let unlinkedFirst = PlanItem(title: "首次无关联")
        var linkedDuplicate = unlinkedFirst
        linkedDuplicate.key = key

        let index = TaskMaterialIndex(items: [unlinkedFirst, linkedDuplicate])

        #expect(index.documents(for: unlinkedFirst.id).isEmpty)
        #expect(index.tasks(for: key).isEmpty)
    }

    @Test("仅有补充资料的任务也可被索引")
    func materialsOnlyTaskIsIndexed() {
        let materialKey = EntryKey(library: UUID(), document: UUID())

        var task = PlanItem(title: "仅补充资料")
        task.materials = [TaskMaterial(key: materialKey, anchor: nil)]

        let index = TaskMaterialIndex(items: [task])

        #expect(index.documents(for: task.id) == [materialKey])
        #expect(index.tasks(for: materialKey) == [task.id])
    }

    @Test("忽略 missing 任务且不影响同 UUID 的后续有效任务")
    func missingItemsAreIgnored() {
        let library = UUID()
        let missingKey = EntryKey(library: library, document: UUID())
        let missingMaterialKey = EntryKey(library: library, document: UUID())
        let activeKey = EntryKey(library: library, document: UUID())

        var missingOnly = PlanItem(title: "已缺失")
        missingOnly.missing = true
        missingOnly.key = missingKey
        missingOnly.materials = [TaskMaterial(key: missingMaterialKey, anchor: nil)]

        var missingThenActive = PlanItem(title: "先缺失后有效")
        missingThenActive.missing = true
        missingThenActive.key = missingKey

        var activeCopy = missingThenActive
        activeCopy.missing = false
        activeCopy.key = activeKey

        let index = TaskMaterialIndex(items: [missingOnly, missingThenActive, activeCopy])

        #expect(index.documents(for: missingOnly.id).isEmpty)
        #expect(index.tasks(for: missingKey).isEmpty)
        #expect(index.tasks(for: missingMaterialKey).isEmpty)
        #expect(index.documents(for: activeCopy.id) == [activeKey])
        #expect(index.tasks(for: activeKey) == [activeCopy.id])
    }

    @Test("10000 条规模构建与反查并打印耗时")
    func scalePerformanceTenThousandItems() throws {
        let libraries = (0..<ScaleTestConfig.libraryCount).map { _ in UUID() }
        let sharedDocumentIDs = (0..<ScaleTestConfig.documentsPerLibrary).map { _ in UUID() }
        var documentKeys: [EntryKey] = []
        documentKeys.reserveCapacity(libraries.count * sharedDocumentIDs.count)
        for library in libraries {
            for document in sharedDocumentIDs {
                documentKeys.append(EntryKey(library: library, document: document))
            }
        }

        let keyCount = documentKeys.count
        var items: [PlanItem] = []
        items.reserveCapacity(ScaleTestConfig.taskCount)

        var expectedActiveCount = 0
        var firstActiveTask: (id: UUID, keys: [EntryKey])?
        var lastActiveTask: (id: UUID, keys: [EntryKey])?
        var firstMissingID: UUID?

        for i in 0..<ScaleTestConfig.taskCount {
            let isMissing = i % ScaleTestConfig.missingStride == 0
            var task = PlanItem(title: "任务 \(i)")
            task.missing = isMissing

            let primaryKey = documentKeys[i % keyCount]
            task.key = primaryKey

            var materials: [TaskMaterial] = []
            materials.reserveCapacity(ScaleTestConfig.materialsPerTask)
            var expectedKeys: [EntryKey] = [primaryKey]
            expectedKeys.reserveCapacity(1 + ScaleTestConfig.materialsPerTask)

            for offset in 1...ScaleTestConfig.materialsPerTask {
                let materialKey = documentKeys[(i + offset) % keyCount]
                materials.append(TaskMaterial(key: materialKey, anchor: nil))
                expectedKeys.append(materialKey)
            }
            task.materials = materials
            items.append(task)

            if isMissing {
                if firstMissingID == nil {
                    firstMissingID = task.id
                }
            } else {
                expectedActiveCount += 1
                if firstActiveTask == nil {
                    firstActiveTask = (task.id, expectedKeys)
                }
                lastActiveTask = (task.id, expectedKeys)
            }
        }

        let clock = ContinuousClock()
        let buildStart = clock.now
        let index = TaskMaterialIndex(items: items)
        let buildDuration = buildStart.duration(to: clock.now)

        let lookupStart = clock.now
        var totalIndexedLinks = 0
        for key in documentKeys {
            totalIndexedLinks += index.tasks(for: key).count
        }
        let lookupDuration = lookupStart.duration(to: clock.now)

        print("TaskMaterialIndex build (\(ScaleTestConfig.taskCount) items, \(expectedActiveCount) active): \(buildDuration)")
        print("TaskMaterialIndex lookup (\(keyCount) keys): \(lookupDuration)")

        let firstTask = try #require(firstActiveTask)
        let lastTask = try #require(lastActiveTask)
        let missingID = try #require(firstMissingID)

        #expect(totalIndexedLinks == expectedActiveCount * (1 + ScaleTestConfig.materialsPerTask))
        #expect(index.documents(for: firstTask.id) == firstTask.keys)
        #expect(index.documents(for: lastTask.id) == lastTask.keys)
        #expect(index.documents(for: missingID).isEmpty)
    }
}
