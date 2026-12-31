import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("计划中心智能视图")
struct PlannerSmartViewTests {
    private func home() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString,
                                                         directoryHint: .isDirectory)
    }

    @Test("相对日期在应用时解析并保留筛选条件")
    func resolvesRelativeDateAndFilter() throws {
        let now = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 15)))
        let view = PlannerSmartView(name: "待处理", target: .taskBoard,
                                    dateRule: .currentWeek, source: .local,
                                    onlyUnfinished: true, hideUnavailable: true)
        let filter = try view.filter(now: now)
        #expect(filter.scope == .week)
        #expect(filter.focus == PlanPolicy.calendar.startOfDay(for: now))
        #expect(filter.source == .local)
        #expect(filter.hideUnavailable)
        #expect(!filter.showCancelled)
        let application = try view.application(now: now)
        #expect(application.target == .taskBoard)
        #expect(application.onlyUnfinished)
    }

    @Test("规则编码往返并拒绝矛盾条件")
    func codableAndValidation() throws {
        let view = PlannerSmartView(name: "本周本地", target: .quadrants,
                                    dateRule: .currentWeek, source: .markdown,
                                    onlyUnfinished: false, showCancelled: true,
                                    quadrantQuery: "漏洞", quadrantRailQuery: "未分级")
        try view.validate()
        let copy = try JSONDecoder().decode(PlannerSmartView.self,
                                             from: JSONEncoder().encode(view))
        #expect(copy == view)
        #expect(copy.quadrantQuery == "漏洞")
        #expect(throws: PlannerSmartView.Validation.invalidCombination) {
            try PlannerSmartView(name: "矛盾", dateRule: .review,
                                 onlyUnfinished: true).validate()
        }
        #expect(throws: PlannerSmartView.Validation.invalidCombination) {
            try PlannerSmartView(name: "矛盾", onlyUnfinished: true,
                                 showCancelled: true).validate()
        }
        #expect(throws: PlannerSmartView.Validation.invalidName) {
            try PlannerSmartView(name: "\n").validate()
        }
        #expect(throws: PlannerSmartView.Validation.invalidQuery) {
            try PlannerSmartView(name: "过长", boardQuery: String(repeating: "x", count: PlannerSmartViewStore.Policy.maxQuery + 1)).validate()
        }
    }

    @Test("存储隔离、更新和重复名称校验")
    func storeRoundTripAndDuplicateNames() throws {
        let root = home()
        let store = PlannerSmartViewStore(home: root)
        let first = PlannerSmartView(name: "今天")
        let next = try store.upserting(first, into: [])
        try store.save(next)
        #expect(store.load() == next)

        let updated = PlannerSmartView(id: first.id, name: "今天改名", dateRule: .currentWeek)
        let replaced = try store.upserting(updated, into: next)
        #expect(replaced.count == 1)
        try store.save(replaced)
        #expect(store.load().first?.name == "今天改名")

        let duplicate = PlannerSmartView(name: "今天改名")
        #expect(throws: PlannerSmartViewStore.Validation.duplicateName) {
            try store.upserting(duplicate, into: replaced)
        }
        #expect(store.load().count == 1)
    }

    @Test("损坏归档读取为空且不会创建替代文件")
    func corruptedArchiveIsIgnored() throws {
        let root = home()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = try LocalArchiveFile<PlannerSmartViewStore.ArchivePolicy>(home: root)
        try archive.publish(Data("{坏".utf8), replacing: nil)
        let store = PlannerSmartViewStore(home: root)
        #expect(store.load().isEmpty)
        #expect(FileManager.default.fileExists(atPath: store.url.path))
    }
}
