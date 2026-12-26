import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("专注模式计时累加与本机边界保护")
struct FocusTimerTests {
    private func isolated(_ run: @MainActor (PlanStore) throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await MainActor.run { try run(PlanStore(home: root)) }
    }

    @Test("备注超出上限保存失败保留草稿与计时，修正后仅累计一次")
    func savePreservesDraftAndElapsedOnNoteLimitError() async throws {
        try await isolated { store in
            let item = PlanItem(title: "专注测试")
            try store.save(item, replacing: nil)
            let saved = try #require(store.items.first { $0.id == item.id })
            let session = FocusSessionState(item: saved, returnFilter: PlanFilter(scope: .day))
            session.elapsedSeconds = 120
            session.noteDraft = String(repeating: "a", count: PlanPolicy.maxNote + 1)

            #expect(throws: (any Error).self) {
                try session.save(to: store, recordTime: true)
            }
            #expect(session.elapsedSeconds == 120)
            #expect(store.items.first { $0.id == item.id }?.actualMinutes == nil)

            session.noteDraft = "已修正"
            try session.save(to: store, recordTime: true)
            #expect(session.elapsedSeconds == 0)
            let updated = try #require(store.items.first { $0.id == item.id })
            #expect(updated.actualMinutes == 2)
            #expect(updated.note == "已修正")

            try session.save(to: store, recordTime: true)
            #expect(store.items.first { $0.id == item.id }?.actualMinutes == 2)
        }
    }

    @Test("不足 1 分钟不写入，多轮专注正确累加至 actualMinutes 且永不覆盖 estimatedMinutes")
    func accumulationDoesNotOverwriteEstimate() async throws {
        #expect(FocusTimerMath.accumulatedMinutes(existing: nil, addedSeconds: 59) == nil)
        #expect(FocusTimerMath.accumulatedMinutes(existing: nil, addedSeconds: 60) == 1)
        #expect(FocusTimerMath.accumulatedMinutes(existing: 25, addedSeconds: 1500) == 50)
        #expect(FocusTimerMath.accumulatedMinutes(existing: 59_990, addedSeconds: 3600) == PlanCapacitySettings.actualMinutesRange.upperBound)
        #expect(FocusTimerMath.formatClock(125) == "02:05")
        #expect(FocusTimerMath.formatClock(3665) == "1:01:05")

        try await isolated { store in
            let day = PlanPolicy.calendar.startOfDay(for: .now)
            let local = PlanItem(title: "深度写作", planned: day, estimatedMinutes: 90)
            try store.save(local, replacing: nil)
            let saved = try #require(store.items.first)

            var afterFocus = saved
            afterFocus.actualMinutes = FocusTimerMath.accumulatedMinutes(existing: saved.actualMinutes, addedSeconds: 2280) // 38m
            try store.save(afterFocus, replacing: saved)

            let updated = try #require(store.items.first)
            #expect(updated.actualMinutes == 38)
            #expect(updated.estimatedMinutes == 90)

            // OmniFocus item can also record local actualMinutes without touching external fields.
            let record = OmniPlanRecord(id: "r_focus", title: "外部研究", project: nil, tags: [],
                                        planned: day, due: nil, completed: nil, status: .open)
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: ["r_focus"], parents: [:],
                                      tags: [], plannedDates: ["r_focus": day], displayOnly: [],
                                      completionStates: ["r_focus": .init(repeating: false, past: false, modified: nil)],
                                      taskMeta: ["r_focus": .init(estimatedMinutes: 60, availability: .available)])
            try store.mergeSnapshot(OmniSnapshot(items: [record], catalog: catalog), links: [], at: day)
            let remote = try #require(store.items.first { $0.remoteID == "r_focus" })
            var remoteFocus = remote
            remoteFocus.actualMinutes = FocusTimerMath.accumulatedMinutes(existing: nil, addedSeconds: 1800) // 30m
            try store.save(remoteFocus, replacing: remote)

            let remoteSaved = try #require(store.items.first { $0.remoteID == "r_focus" })
            #expect(remoteSaved.actualMinutes == 30)
            #expect(PlanTimeModel.effectiveEstimatedMinutes(for: remoteSaved, catalog: store.catalog) == 60)
        }
    }

    @MainActor
    @Test("FocusSessionState 倒计时与正计时模式切换重置秒数并正确判断完成")
    func sessionModes() {
        let item = PlanItem(title: "专注任务")
        let session = FocusSessionState(item: item, returnFilter: PlanFilter(scope: .day))
        #expect(session.mode == .stopwatch && session.displayedSeconds == 0 && !session.countdownFinished)

        session.reset(to: .countdown(minutes: 25))
        #expect(session.displayedSeconds == 1500)
        session.elapsedSeconds = 1500
        #expect(session.displayedSeconds == 0 && session.countdownFinished && session.pendingMinutes == 25)

        session.reset(to: .stopwatch)
        #expect(session.elapsedSeconds == 0 && !session.running)
    }
}
