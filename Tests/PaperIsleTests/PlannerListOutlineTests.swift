import Foundation
import Testing
@testable import PaperIsle

@Suite struct PlannerListOutlineTests {
    private enum Fixture {
        static let depthZero = 0
        static let depthOne = 1
        static let depthTwo = 2
        static let zeroCount = 0
        static let one = 1
        static let two = 2
        static let four = 4
        static let parentTitle = "父任务"
        static let groupTitle = "分组"
        static let subGroupTitle = "子组"
        static let sameGroupTitle = "同名组"
        static let sameParentTitle = "同名父"
        static let standaloneTitle = "单独任务标题"
        static let unusedTitle = "未到达"
        static let blankTitle = "   "
        static let titleUnit = "字"
    }

    private actor Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false

        func wait() async {
            if released {
                return
            }
            await withCheckedContinuation { continuation in
                waiter = continuation
            }
        }

        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }

    @Test func tasksParentFirstAndChildFirstMatch() throws {
        let parentID = UUID()
        let childID = UUID()
        let parents = [childID: parentID]
        let titles = [parentID: Fixture.parentTitle]
        let expected = [
            TaskBoardOutline.Row(
                id: parentID,
                depth: Fixture.depthZero,
                title: nil,
                count: Fixture.one
            ),
            TaskBoardOutline.Row(
                id: childID,
                depth: Fixture.depthOne,
                title: nil,
                count: Fixture.zeroCount
            )
        ]

        let parentFirst = try TaskBoardOutline(
            tasks: [parentID, childID],
            parents: parents,
            titles: titles
        )
        let childFirst = try TaskBoardOutline(
            tasks: [childID, parentID],
            parents: parents,
            titles: titles
        )

        #expect(parentFirst.rows == expected)
        #expect(childFirst.rows == expected)
        #expect(parentFirst.ancestors(of: childID) == [parentID])
        #expect(parentFirst.ancestors(of: parentID).isEmpty)
        #expect(childFirst.ancestors(of: childID) == [parentID])
    }

    @Test func tasksInterleavedMultiLevelSameTitleAndFolding() throws {
        let groupOne = UUID()
        let groupTwo = UUID()
        let parentOne = UUID()
        let absentMiddle = UUID()
        let parentThree = UUID()
        let childA = UUID()
        let childB = UUID()
        let childC = UUID()
        let childD = UUID()
        let standalone = UUID()
        let unused = UUID()

        let outline = try TaskBoardOutline(
            tasks: [childA, childD, parentOne, childC, standalone, parentThree, childB, groupOne],
            parents: [
                childA: parentOne,
                parentOne: groupOne,
                childB: parentOne,
                childC: absentMiddle,
                absentMiddle: groupOne,
                childD: parentThree,
                parentThree: groupTwo
            ],
            titles: [
                groupOne: Fixture.sameGroupTitle,
                groupTwo: Fixture.sameGroupTitle,
                parentOne: Fixture.sameParentTitle,
                absentMiddle: Fixture.subGroupTitle,
                parentThree: Fixture.sameParentTitle,
                standalone: Fixture.standaloneTitle,
                unused: Fixture.unusedTitle
            ]
        )

        let expected = [
            TaskBoardOutline.Row(id: groupOne, depth: Fixture.depthZero, title: nil, count: Fixture.four),
            TaskBoardOutline.Row(id: parentOne, depth: Fixture.depthOne, title: nil, count: Fixture.two),
            TaskBoardOutline.Row(id: childA, depth: Fixture.depthTwo, title: nil, count: Fixture.zeroCount),
            TaskBoardOutline.Row(id: childB, depth: Fixture.depthTwo, title: nil, count: Fixture.zeroCount),
            TaskBoardOutline.Row(id: absentMiddle, depth: Fixture.depthOne, title: Fixture.subGroupTitle, count: Fixture.one),
            TaskBoardOutline.Row(id: childC, depth: Fixture.depthTwo, title: nil, count: Fixture.zeroCount),
            TaskBoardOutline.Row(id: groupTwo, depth: Fixture.depthZero, title: Fixture.sameGroupTitle, count: Fixture.two),
            TaskBoardOutline.Row(id: parentThree, depth: Fixture.depthOne, title: nil, count: Fixture.one),
            TaskBoardOutline.Row(id: childD, depth: Fixture.depthTwo, title: nil, count: Fixture.zeroCount),
            TaskBoardOutline.Row(id: standalone, depth: Fixture.depthZero, title: nil, count: Fixture.zeroCount)
        ]

        #expect(outline.rows == expected)
        #expect(outline.visible(collapsed: []) == expected)
        #expect(outline.visible(collapsed: [standalone]) == expected)
        #expect(
            outline.visible(collapsed: [parentOne, groupTwo]).map(\.id)
                == [groupOne, parentOne, absentMiddle, childC, groupTwo, standalone]
        )
        #expect(outline.ancestors(of: childC) == [absentMiddle, groupOne])
        #expect(outline.ancestors(of: childD) == [parentThree, groupTwo])
        #expect(outline.ancestors(of: unused).isEmpty)
    }

    @Test func tasksAbsentGroupChainExcludesAuxiliaryHeadersFromCount() throws {
        let actualRoot = UUID()
        let absentMiddle = UUID()
        let actualLeaf = UUID()

        let outline = try TaskBoardOutline(
            tasks: [actualRoot, actualLeaf],
            parents: [absentMiddle: actualRoot, actualLeaf: absentMiddle],
            titles: [
                actualRoot: Fixture.groupTitle,
                absentMiddle: Fixture.subGroupTitle
            ]
        )

        #expect(
            outline.rows == [
                TaskBoardOutline.Row(id: actualRoot, depth: Fixture.depthZero, title: nil, count: Fixture.one),
                TaskBoardOutline.Row(id: absentMiddle, depth: Fixture.depthOne, title: Fixture.subGroupTitle, count: Fixture.one),
                TaskBoardOutline.Row(id: actualLeaf, depth: Fixture.depthTwo, title: nil, count: Fixture.zeroCount)
            ]
        )
        #expect(
            outline.visible(collapsed: [actualRoot]).map(\.id) == [actualRoot]
        )
    }

    @Test func tasksEmptyInputReturnsEmptyOutline() throws {
        let outline = try TaskBoardOutline(tasks: [], parents: [:], titles: [UUID(): Fixture.groupTitle])
        #expect(outline.rows.isEmpty)
        #expect(outline.visible(collapsed: [UUID()]).isEmpty)
        #expect(outline.ancestors(of: UUID()).isEmpty)
    }

    @Test func tasksRejectInvalidHierarchyInputs() {
        let a = UUID()
        let b = UUID()
        let c = UUID()

        #expect(throws: (any Error).self) {
            try TaskBoardOutline(tasks: [a, a], parents: [:], titles: [:])
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(tasks: [a], parents: [a: b], titles: [:])
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(tasks: [a, b], parents: [b: a], titles: [:])
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(tasks: [b, a], parents: [b: a], titles: [:])
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(tasks: [a, b], parents: [b: a], titles: [a: Fixture.blankTitle])
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                tasks: [a],
                parents: [a: b],
                titles: [b: String(repeating: Fixture.titleUnit, count: PlanPolicy.maxTitle + Fixture.one)]
            )
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(tasks: [a], parents: [a: a], titles: [a: Fixture.parentTitle])
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                tasks: [a, b],
                parents: [a: b, b: a],
                titles: [a: Fixture.parentTitle, b: Fixture.groupTitle]
            )
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                tasks: [a],
                parents: [a: b, b: c, c: b],
                titles: [b: Fixture.groupTitle, c: Fixture.subGroupTitle]
            )
        }
    }

    @Test func tasksRespectMaxDepthAndMaxItems() throws {
        let maxDepth = PlanPolicy.maxDepth
        let validChain = (Fixture.depthZero ... maxDepth).map { _ in UUID() }
        var validParents: [UUID: UUID] = [:]
        var validTitles: [UUID: String] = [:]
        for index in Fixture.one ..< validChain.count {
            let parent = validChain[index - Fixture.one]
            validParents[validChain[index]] = parent
            validTitles[parent] = Fixture.groupTitle
        }

        let validOutline = try TaskBoardOutline(
            tasks: [validChain[maxDepth]],
            parents: validParents,
            titles: validTitles
        )
        #expect(validOutline.rows.count == validChain.count)
        #expect(validOutline.rows.last?.depth == maxDepth)

        let tooDeepLeaf = UUID()
        var tooDeepParents = validParents
        var tooDeepTitles = validTitles
        tooDeepParents[tooDeepLeaf] = validChain[maxDepth]
        tooDeepTitles[validChain[maxDepth]] = Fixture.parentTitle
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                tasks: [tooDeepLeaf],
                parents: tooDeepParents,
                titles: tooDeepTitles
            )
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                tasks: [validChain[maxDepth], tooDeepLeaf],
                parents: tooDeepParents,
                titles: tooDeepTitles
            )
        }

        let maxItems = PlanPolicy.maxItems
        let exactTasks = (Fixture.depthZero ..< maxItems).map { _ in UUID() }
        let overlapParent = exactTasks[Fixture.depthZero]
        let overlapChild = exactTasks[Fixture.one]
        let exactOutline = try TaskBoardOutline(
            tasks: exactTasks,
            parents: [overlapChild: overlapParent],
            titles: [overlapParent: Fixture.parentTitle]
        )
        #expect(exactOutline.rows.count == maxItems)

        let absentOverflow = UUID()
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                tasks: exactTasks,
                parents: [overlapParent: absentOverflow],
                titles: [absentOverflow: Fixture.groupTitle]
            )
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                tasks: exactTasks + [UUID()],
                parents: [:],
                titles: [:]
            )
        }
    }

    @Test func cancelledTaskThrows() async {
        let gate = Gate()
        let task = Task {
            await gate.wait()
            return try TaskBoardOutline(
                tasks: [UUID()],
                parents: [:],
                titles: [:]
            )
        }
        task.cancel()
        await gate.release()
        await #expect(throws: (any Error).self) {
            try await task.value
        }
    }

    @Test func leafOnlyModeStillRejectsConflictsAndTitlesOnLeaves() throws {
        let parentID = UUID()
        let leafID = UUID()

        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                ids: [parentID, leafID],
                parents: [leafID: parentID],
                titles: [parentID: Fixture.groupTitle]
            )
        }
        #expect(throws: (any Error).self) {
            try TaskBoardOutline(
                ids: [leafID],
                parents: [:],
                titles: [leafID: Fixture.standaloneTitle]
            )
        }

        let outline = try TaskBoardOutline(
            ids: [leafID],
            parents: [leafID: parentID],
            titles: [parentID: Fixture.groupTitle]
        )
        #expect(
            outline.rows == [
                TaskBoardOutline.Row(id: parentID, depth: Fixture.depthZero, title: Fixture.groupTitle, count: Fixture.one),
                TaskBoardOutline.Row(id: leafID, depth: Fixture.depthOne, title: nil, count: Fixture.zeroCount)
            ]
        )
    }
}
