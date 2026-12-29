import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite struct TaskBoardOutlineTests {
    private enum Sample {
        static let alpha = "课程甲", beta = "课程乙", work = "同名课程", shared = "共用上级"
        static let root = "课程", first = "第一节", second = "第二节", third = "第三节"
        static let outer = "讲义", inner = "练习", other = "复习", unused = "不在本列"
        static let group = "任务组", loop = "自引用", parent = "上级", child = "下级", overflow = "超出层级"
        static let step = 1
        static let invalidTitles = ["", " ", "换\n行", String(repeating: "字", count: PlanPolicy.maxTitle + step)]
        static func title(_ index: Int) -> String { "任务 \(index)" }
    }

    private func makeChain(
        depth: Int
    ) -> (leaf: UUID, groups: [UUID], parents: [UUID: UUID], titles: [UUID: String]) {
        let leaf = UUID()
        var groups: [UUID] = []
        groups.reserveCapacity(depth)
        var parents: [UUID: UUID] = [:]
        var titles: [UUID: String] = [:]

        var child = leaf
        for level in Int.zero..<depth {
            let group = UUID()
            groups.append(group)
            parents[child] = group
            titles[group] = Sample.title(level)
            child = group
        }
        return (leaf, groups, parents, titles)
    }

    @Test func interleavedGroupsFollowFirstAppearanceOrder() throws {
        let groupA = UUID(), groupB = UUID(), a1 = UUID()
        let a2 = UUID(), b1 = UUID(), b2 = UUID()
        let plain = UUID()

        let outline = try TaskBoardOutline(
            ids: [a1, b1, plain, a2, b2],
            parents: [a1: groupA, b1: groupB, a2: groupA, b2: groupB],
            titles: [groupA: Sample.alpha, groupB: Sample.beta]
        )

        #expect(outline.rows == [
            .init(id: groupA, depth: 0, title: Sample.alpha, count: 2),
            .init(id: a1, depth: 1, title: nil, count: 0),
            .init(id: a2, depth: 1, title: nil, count: 0),
            .init(id: groupB, depth: 0, title: Sample.beta, count: 2),
            .init(id: b1, depth: 1, title: nil, count: 0),
            .init(id: b2, depth: 1, title: nil, count: 0),
            .init(id: plain, depth: 0, title: nil, count: 0)
        ])
    }

    @Test func nestedGroupsFollowFirstAppearanceOrderWithinEachLevel() throws {
        let root = UUID(), group1 = UUID(), group2 = UUID()
        let x1 = UUID(), x2 = UUID(), y1 = UUID()
        let y2 = UUID(), z1 = UUID(), z2 = UUID()

        let outline = try TaskBoardOutline(
            ids: [x1, y1, z1, x2, y2, z2],
            parents: [
                x1: group1, x2: group1,
                y1: group2, y2: group2,
                z1: root, z2: root,
                group1: root, group2: root
            ],
            titles: [root: Sample.root, group1: Sample.first, group2: Sample.second]
        )

        #expect(outline.rows == [
            .init(id: root, depth: 0, title: Sample.root, count: 6),
            .init(id: group1, depth: 1, title: Sample.first, count: 2),
            .init(id: x1, depth: 2, title: nil, count: 0),
            .init(id: x2, depth: 2, title: nil, count: 0),
            .init(id: group2, depth: 1, title: Sample.second, count: 2),
            .init(id: y1, depth: 2, title: nil, count: 0),
            .init(id: y2, depth: 2, title: nil, count: 0),
            .init(id: z1, depth: 1, title: nil, count: 0),
            .init(id: z2, depth: 1, title: nil, count: 0)
        ])
    }

    @Test func sameTitlesAtMultipleLevelsRemainDistinctByID() throws {
        let outer = UUID(), inner = UUID(), sibling = UUID()
        let leaf1 = UUID(), leaf2 = UUID()

        let outline = try TaskBoardOutline(
            ids: [leaf1, leaf2],
            parents: [
                leaf1: inner,
                inner: outer,
                leaf2: sibling
            ],
            titles: [
                outer: Sample.work,
                inner: Sample.work,
                sibling: Sample.work
            ]
        )

        #expect(outline.rows == [
            .init(id: outer, depth: 0, title: Sample.work, count: 1),
            .init(id: inner, depth: 1, title: Sample.work, count: 1),
            .init(id: leaf1, depth: 2, title: nil, count: 0),
            .init(id: sibling, depth: 0, title: Sample.work, count: 1),
            .init(id: leaf2, depth: 1, title: nil, count: 0)
        ])
    }

    @Test func plainLeavesAndEmptyInput() throws {
        let unusedGroup = UUID(), unusedChild = UUID()
        let emptyOutline = try TaskBoardOutline(
            ids: [],
            parents: [unusedChild: unusedGroup],
            titles: [unusedGroup: Sample.unused]
        )
        #expect(emptyOutline.rows.isEmpty)
        #expect(emptyOutline.visible(collapsed: [unusedGroup]).isEmpty)
        #expect(emptyOutline.ancestors(of: unusedChild).isEmpty)

        let first = UUID(), second = UUID(), third = UUID()
        let flat = try TaskBoardOutline(ids: [first, second, third], parents: [:], titles: [:])
        #expect(flat.rows == [
            .init(id: first, depth: 0, title: nil, count: 0),
            .init(id: second, depth: 0, title: nil, count: 0),
            .init(id: third, depth: 0, title: nil, count: 0)
        ])
        #expect(flat.ancestors(of: first).isEmpty)
    }

    @Test func columnsAreIndependentAndHideUnreachableParents() throws {
        let sharedRoot = UUID(), visibleLeaf = UUID(), otherColumnLeaf = UUID()
        let otherRoot = UUID(), brokenA = UUID(), brokenB = UUID()

        let outline = try TaskBoardOutline(
            ids: [visibleLeaf],
            parents: [
                visibleLeaf: sharedRoot,
                otherColumnLeaf: sharedRoot,
                brokenA: brokenB,
                brokenB: brokenA
            ],
            titles: [
                sharedRoot: Sample.shared,
                otherRoot: Sample.other
            ]
        )

        #expect(outline.rows == [
            .init(id: sharedRoot, depth: 0, title: Sample.shared, count: 1),
            .init(id: visibleLeaf, depth: 1, title: nil, count: 0)
        ])
        #expect(outline.ancestors(of: visibleLeaf) == [sharedRoot])
        #expect(outline.ancestors(of: otherColumnLeaf).isEmpty)
        #expect(outline.ancestors(of: otherRoot).isEmpty)
    }

    @Test func collapseHidesOnlyDescendantsAndKeepsHeaderAndCount() throws {
        let outer = UUID(), inner = UUID(), other = UUID()
        let innerLeaf = UUID(), outerLeaf = UUID(), otherLeaf = UUID()

        let outline = try TaskBoardOutline(
            ids: [innerLeaf, outerLeaf, otherLeaf],
            parents: [
                innerLeaf: inner,
                inner: outer,
                outerLeaf: outer,
                otherLeaf: other
            ],
            titles: [outer: Sample.outer, inner: Sample.inner, other: Sample.other]
        )

        #expect(outline.visible(collapsed: []) == outline.rows)
        #expect(outline.visible(collapsed: [innerLeaf, UUID()]) == outline.rows)

        #expect(outline.visible(collapsed: [inner]) == [
            .init(id: outer, depth: 0, title: Sample.outer, count: 2),
            .init(id: inner, depth: 1, title: Sample.inner, count: 1),
            .init(id: outerLeaf, depth: 1, title: nil, count: 0),
            .init(id: other, depth: 0, title: Sample.other, count: 1),
            .init(id: otherLeaf, depth: 1, title: nil, count: 0)
        ])

        #expect(outline.visible(collapsed: [outer]) == [
            .init(id: outer, depth: 0, title: Sample.outer, count: 2),
            .init(id: other, depth: 0, title: Sample.other, count: 1),
            .init(id: otherLeaf, depth: 1, title: nil, count: 0)
        ])

        #expect(outline.visible(collapsed: [outer, inner]) == [
            .init(id: outer, depth: 0, title: Sample.outer, count: 2),
            .init(id: other, depth: 0, title: Sample.other, count: 1),
            .init(id: otherLeaf, depth: 1, title: nil, count: 0)
        ])
    }

    @Test func ancestorsReturnsOnlyVisibleTreeAncestors() throws {
        let root = UUID(), childGroup = UUID(), leaf = UUID()
        let topLeaf = UUID()

        let outline = try TaskBoardOutline(
            ids: [leaf, topLeaf],
            parents: [leaf: childGroup, childGroup: root],
            titles: [root: Sample.root, childGroup: Sample.child]
        )

        #expect(outline.ancestors(of: leaf) == [childGroup, root])
        #expect(outline.ancestors(of: childGroup) == [root])
        #expect(outline.ancestors(of: root).isEmpty)
        #expect(outline.ancestors(of: topLeaf).isEmpty)
        #expect(outline.ancestors(of: UUID()).isEmpty)
    }

    @Test func rejectsDuplicateLeaves() {
        let leaf = UUID()
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [leaf, leaf], parents: [:], titles: [:])
        }
    }

    @Test func rejectsLeafActingAsGroup() {
        let a = UUID(), b = UUID()

        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [a, b], parents: [b: a], titles: [a: Sample.group])
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [a, b], parents: [b: a], titles: [:])
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [a], parents: [:], titles: [a: Sample.group])
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [a], parents: [a: a], titles: [a: Sample.loop])
        }
    }

    @Test func rejectsInvalidParentTitles() {
        let leaf = UUID(), group = UUID()
        for title in Sample.invalidTitles {
            #expect(throws: Problem.self) {
                _ = try TaskBoardOutline(ids: [leaf], parents: [leaf: group], titles: [group: title])
            }
        }
    }

    @Test func rejectsMissingTitleInParentChain() {
        let leaf = UUID(), parent = UUID(), grandparent = UUID()

        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [leaf], parents: [leaf: parent], titles: [:])
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(
                ids: [leaf],
                parents: [leaf: parent, parent: grandparent],
                titles: [parent: Sample.parent]
            )
        }
    }

    @Test func rejectsCyclesInParentChain() {
        let leaf = UUID(), g1 = UUID(), g2 = UUID()
        let g3 = UUID()

        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(
                ids: [leaf],
                parents: [leaf: g1, g1: g1],
                titles: [g1: Sample.loop]
            )
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(
                ids: [leaf],
                parents: [leaf: g1, g1: g2, g2: g1],
                titles: [g1: Sample.first, g2: Sample.second]
            )
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(
                ids: [leaf],
                parents: [leaf: g1, g1: g2, g2: g3, g3: g1],
                titles: [g1: Sample.first, g2: Sample.second, g3: Sample.third]
            )
        }
    }

    @Test func enforcesDepthLimit() throws {
        let valid = makeChain(depth: PlanPolicy.maxDepth)
        let outline = try TaskBoardOutline(
            ids: [valid.leaf],
            parents: valid.parents,
            titles: valid.titles
        )
        #expect(outline.rows.last?.id == valid.leaf)
        #expect(outline.rows.last?.depth == PlanPolicy.maxDepth)

        let tooDeep = makeChain(depth: PlanPolicy.maxDepth + Sample.step)
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(
                ids: [tooDeep.leaf],
                parents: tooDeep.parents,
                titles: tooDeep.titles
            )
        }

        if let deepest = valid.groups.first {
            let extraLeaf = UUID()
            let extraGroup = UUID()
            var parents = valid.parents
            var titles = valid.titles
            parents[extraLeaf] = extraGroup
            parents[extraGroup] = deepest
            titles[extraGroup] = Sample.overflow
            #expect(throws: Problem.self) {
                _ = try TaskBoardOutline(
                    ids: [valid.leaf, extraLeaf],
                    parents: parents,
                    titles: titles
                )
            }
        }
    }

    @Test func enforcesItemLimits() {
        let leaf = UUID()
        let overIDs = (Int.zero...PlanPolicy.maxItems).map { _ in UUID() }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: overIDs, parents: [:], titles: [:])
        }

        var overParents: [UUID: UUID] = [:]
        overParents.reserveCapacity(PlanPolicy.maxItems + Sample.step)
        for _ in Int.zero...PlanPolicy.maxItems {
            overParents[UUID()] = UUID()
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [leaf], parents: overParents, titles: [:])
        }

        var overTitles: [UUID: String] = [:]
        overTitles.reserveCapacity(PlanPolicy.maxItems + Sample.step)
        for index in Int.zero...PlanPolicy.maxItems {
            overTitles[UUID()] = Sample.title(index)
        }
        #expect(throws: Problem.self) {
            _ = try TaskBoardOutline(ids: [leaf], parents: [:], titles: overTitles)
        }

        if PlanPolicy.maxItems > .zero, PlanPolicy.maxDepth > .zero {
            let group = UUID()
            let maxLeaves = (Int.zero..<PlanPolicy.maxItems).map { _ in UUID() }
            let parents = Dictionary(uniqueKeysWithValues: maxLeaves.map { ($0, group) })
            #expect(throws: Problem.self) {
                _ = try TaskBoardOutline(
                    ids: maxLeaves,
                    parents: parents,
                    titles: [group: Sample.group]
                )
            }
        }
    }

    @Test func respectsTaskCancellation() async {
        let leaf = UUID()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try TaskBoardOutline(ids: [leaf], parents: [:], titles: [:])
        }
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }
}
