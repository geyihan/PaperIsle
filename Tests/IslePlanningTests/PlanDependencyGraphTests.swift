import Foundation
import IsleCore
import IslePlanning
import Testing

private enum Fixture {
    static let nodeA = UUID(), nodeB = UUID(), nodeC = UUID(), nodeD = UUID()
    static let nodeE = UUID(), nodeF = UUID(), nodeG = UUID(), missingNode = UUID()
    static let dep1 = UUID(), dep2 = UUID(), dep3 = UUID(), dep4 = UUID(), dep5 = UUID()

    static let positiveLagDays = 2
    static let negativeLagDays = -1
}

private func makeDependency(
    id: UUID,
    from predecessorID: UUID,
    to successorID: UUID,
    lagDays: Int = .zero
) -> PlanDependency {
    PlanDependency(
        id: id,
        predecessorID: predecessorID,
        successorID: successorID,
        lagDays: lagDays
    )
}

private func makeChain(count: Int) -> [PlanDependency] {
    var previous = UUID()
    return (0..<count).map { _ in
        let next = UUID()
        defer { previous = next }
        return PlanDependency(predecessorID: previous, successorID: next)
    }
}

private func expectProblem(
    _ expected: Problem,
    _ operation: () throws -> Void
) {
    do {
        try operation()
        Issue.record("未拦截非法依赖图，预期错误为 \(expected.message)")
    } catch {
        #expect((error as? Problem)?.message == expected.message)
    }
}

private final class IterationCounter {
    var iteratorCount = 0
    var yieldedCount = 0
}

private struct CountingSequence<Element>: Sequence {
    let elements: [Element]
    let counter: IterationCounter

    struct Iterator: IteratorProtocol {
        var base: IndexingIterator<[Element]>
        let counter: IterationCounter

        mutating func next() -> Element? {
            guard let element = base.next() else { return nil }
            counter.yieldedCount += 1
            return element
        }
    }

    func makeIterator() -> Iterator {
        counter.iteratorCount += 1
        return Iterator(base: elements.makeIterator(), counter: counter)
    }
}

@Suite struct PlanDependencyGraphTests {
    private struct ActiveCandidate {
        let id: UUID
        let isActive: Bool
    }

    @Test func validDAGPassesWithLazyFilteredActiveIDs() throws {
        let candidates = [
            ActiveCandidate(id: Fixture.nodeA, isActive: true),
            ActiveCandidate(id: Fixture.nodeB, isActive: true),
            ActiveCandidate(id: Fixture.nodeC, isActive: true),
            ActiveCandidate(id: Fixture.nodeD, isActive: true),
            ActiveCandidate(id: Fixture.nodeE, isActive: true),
            ActiveCandidate(id: Fixture.nodeF, isActive: true),
            ActiveCandidate(id: Fixture.nodeG, isActive: true),
            ActiveCandidate(id: Fixture.missingNode, isActive: false)
        ]
        let dependencies = [
            makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB),
            makeDependency(id: Fixture.dep2, from: Fixture.nodeA, to: Fixture.nodeC),
            makeDependency(id: Fixture.dep3, from: Fixture.nodeB, to: Fixture.nodeD),
            makeDependency(id: Fixture.dep4, from: Fixture.nodeC, to: Fixture.nodeD),
            makeDependency(id: Fixture.dep5, from: Fixture.nodeE, to: Fixture.nodeF)
        ]

        let activeIDs = candidates.lazy.filter(\.isActive).map(\.id)
        try PlanDependencyValidator.validate(dependencies, activeIDs: activeIDs)
    }

    @Test func rejectsSelfLoopLagAndDuplicates() {
        let activeIDs = [Fixture.nodeA, Fixture.nodeB, Fixture.nodeC]

        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeA)],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB, lagDays: Fixture.positiveLagDays)],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB, lagDays: Fixture.negativeLagDays)],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [
                    makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB),
                    makeDependency(id: Fixture.dep1, from: Fixture.nodeB, to: Fixture.nodeC)
                ],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [
                    makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB),
                    makeDependency(id: Fixture.dep2, from: Fixture.nodeA, to: Fixture.nodeB)
                ],
                activeIDs: activeIDs
            )
        }
    }

    @Test func rejectsMissingOrInactiveEndpoints() {
        let activeIDs = [Fixture.nodeA, Fixture.nodeB]

        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [makeDependency(id: Fixture.dep1, from: Fixture.missingNode, to: Fixture.nodeB)],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.missingNode)],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [makeDependency(id: Fixture.dep1, from: Fixture.missingNode, to: Fixture.nodeC)],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.invalid) {
            try PlanDependencyValidator.validate(
                [makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB)],
                activeIDs: []
            )
        }
    }

    @Test func rejectsCycles() {
        let activeIDs = [Fixture.nodeA, Fixture.nodeB, Fixture.nodeC, Fixture.nodeD]

        expectProblem(PlanDependencyValidator.cycle) {
            try PlanDependencyValidator.validate(
                [
                    makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB),
                    makeDependency(id: Fixture.dep2, from: Fixture.nodeB, to: Fixture.nodeA)
                ],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.cycle) {
            try PlanDependencyValidator.validate(
                [
                    makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB),
                    makeDependency(id: Fixture.dep2, from: Fixture.nodeB, to: Fixture.nodeC),
                    makeDependency(id: Fixture.dep3, from: Fixture.nodeC, to: Fixture.nodeA)
                ],
                activeIDs: activeIDs
            )
        }
        expectProblem(PlanDependencyValidator.cycle) {
            try PlanDependencyValidator.validate(
                [
                    makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB),
                    makeDependency(id: Fixture.dep2, from: Fixture.nodeB, to: Fixture.nodeC),
                    makeDependency(id: Fixture.dep3, from: Fixture.nodeC, to: Fixture.nodeD),
                    makeDependency(id: Fixture.dep4, from: Fixture.nodeD, to: Fixture.nodeB)
                ],
                activeIDs: activeIDs
            )
        }
    }

    @Test func emptyGraphDoesNotEnumerateActiveIDs() throws {
        let counter = IterationCounter()
        let activeIDs = CountingSequence(elements: [Fixture.nodeA], counter: counter)
        try PlanDependencyValidator.validate([], activeIDs: activeIDs)
        #expect(counter.iteratorCount == 0)
        #expect(counter.yieldedCount == 0)
    }

    @Test func overLimitThrowsFullWithoutEnumeratingActiveIDs() {
        let dependencies = makeChain(count: PlanDependencyValidator.maxDependencies + 1)
        let counter = IterationCounter()
        let activeIDs = CountingSequence(elements: [Fixture.nodeA], counter: counter)
        expectProblem(PlanDependencyValidator.full) {
            try PlanDependencyValidator.validate(dependencies, activeIDs: activeIDs)
        }
        #expect(counter.iteratorCount == 0)
        #expect(counter.yieldedCount == 0)
    }

    @Test func exactLimitChainPasses() throws {
        let count = PlanDependencyValidator.maxDependencies
        let dependencies = makeChain(count: count)
        let activeIDs = dependencies.map(\.predecessorID) + [try #require(dependencies.last?.successorID)]
        try PlanDependencyValidator.validate(dependencies, activeIDs: activeIDs)
    }

    @Test func respectsCancellationWithoutEnumeratingIDs() async {
        let cases: [[PlanDependency]] = [
            [],
            [makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB)],
            makeChain(count: PlanDependencyValidator.maxDependencies + 1)
        ]

        for dependencies in cases {
            let task = Task {
                withUnsafeCurrentTask { current in
                    current?.cancel()
                }
                let counter = IterationCounter()
                let activeIDs = CountingSequence(elements: [Fixture.nodeA, Fixture.nodeB], counter: counter)
                do {
                    try PlanDependencyValidator.validate(dependencies, activeIDs: activeIDs)
                    Issue.record("已取消的校验没有停止")
                } catch is CancellationError {
                    #expect(counter.iteratorCount == 0)
                    #expect(counter.yieldedCount == 0)
                } catch {
                    Issue.record("取消时出现其他错误 \(error)")
                }
            }
            await task.value
        }
    }

    @Test func affectedAndPruningPreserveOrderAndHandleEmptyInputs() {
        let ab = makeDependency(id: Fixture.dep1, from: Fixture.nodeA, to: Fixture.nodeB)
        let bc = makeDependency(id: Fixture.dep2, from: Fixture.nodeB, to: Fixture.nodeC)
        let cd = makeDependency(id: Fixture.dep3, from: Fixture.nodeC, to: Fixture.nodeD)
        let da = makeDependency(id: Fixture.dep4, from: Fixture.nodeD, to: Fixture.nodeA)
        let all = [ab, bc, cd, da]

        #expect(PlanDependencyValidator.affected(by: [], in: all).isEmpty)
        #expect(PlanDependencyValidator.pruning(removedIDs: [], from: all) == all)
        #expect(PlanDependencyValidator.affected(by: [Fixture.nodeA], in: []).isEmpty)
        #expect(PlanDependencyValidator.pruning(removedIDs: [Fixture.nodeA], from: []).isEmpty)
        #expect(PlanDependencyValidator.affected(by: [Fixture.missingNode], in: all).isEmpty)
        #expect(PlanDependencyValidator.pruning(removedIDs: [Fixture.missingNode], from: all) == all)

        #expect(PlanDependencyValidator.affected(by: [Fixture.nodeB], in: all) == [ab, bc])
        #expect(PlanDependencyValidator.pruning(removedIDs: [Fixture.nodeB], from: all) == [cd, da])

        #expect(PlanDependencyValidator.affected(by: [Fixture.nodeA, Fixture.nodeB], in: all) == [ab, bc, da])
        #expect(PlanDependencyValidator.pruning(removedIDs: [Fixture.nodeA, Fixture.nodeB], from: all) == [cd])
    }
}
