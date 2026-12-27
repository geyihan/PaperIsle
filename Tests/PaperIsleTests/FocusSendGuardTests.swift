import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("专注选文与目标去重")
struct FocusSendGuardTests {
    @MainActor @Test func cachedRowTracksMovedTaskAndNeverAdoptsASameNamedReplacement() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let plans = PlanStore(home: home)
        let first = PlanItem(title: "其他任务"), selected = PlanItem(title: "已选任务")
        for item in [first, selected] { try plans.save(item, replacing: nil) }
        let session = FocusSessionState(item: selected, returnFilter: PlanFilter(scope: .day))
        #expect(session.liveTask(in: plans)?.id == selected.id)
        try plans.remove(first)
        #expect(session.liveTask(in: plans)?.id == selected.id)
        var next = selected
        next.note = "变更"
        try plans.save(next, replacing: selected)
        #expect(session.liveTask(in: plans)?.note == next.note)
        try plans.remove(next)
        try plans.save(PlanItem(title: selected.title), replacing: nil)
        #expect(session.liveTask(in: plans) == nil)
    }

    @Test(arguments: ["甲\n甲\n乙", "甲\r甲\r乙", " 甲\r\n\t甲\r\n乙 ", "\n甲\n甲\n乙\n"])
    func duplicateAtAnOverlappingBoundary(_ text: String) {
        #expect(throws: Problem.self) { try FocusSendGuard.check(text, in: "前言\r\n甲\n甲 \r甲\r\n乙\n后记") }
    }

    @Test(arguments: ["\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}"])
    func documentSeparatorMustNotAllowRepeatedAppend(_ ending: String) throws {
        let old = "甲" + ending + "乙"
        try FocusSendGuard.check("丙", in: old)
        #expect(throws: Problem.self) { try FocusSendGuard.check("丙", in: old + ending + "丙") }
    }

    @Test func refusesInvalidOrOverlongSelection() {
        for text in ["", " \t\n", "甲\u{0000}", String(repeating: "甲", count: PlanPolicy.maxNote + 1)] {
            #expect(throws: Problem.self) { try FocusSendGuard.check(text, in: "") }
        }
    }

    @Test func differentTextIsNotASubstringMatch() throws {
        try FocusSendGuard.check("确认", in: "已确认\r\n确认事项")
        try FocusSendGuard.check("甲\n\n乙", in: "甲\n乙")
        try FocusSendGuard.check("甲\n乙", in: "甲\n\n乙")
        try FocusSendGuard.check("确认", in: "")
        let repeated = String(repeating: "甲\n", count: 50_000)
        try FocusSendGuard.check("甲\n甲\n乙", in: repeated)
        #expect(throws: Problem.self) { try FocusSendGuard.check("甲\n甲\n乙", in: repeated + "乙") }
    }
}
