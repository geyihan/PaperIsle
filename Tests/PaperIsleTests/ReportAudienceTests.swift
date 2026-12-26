import Foundation
import Testing
@testable import PaperIsle

@Suite("交付稿受众历史隔离")
struct ReportAudienceTests {
    @MainActor @Test func restoreDoesNotReplaceInactiveSelection() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let session = ReportSession(home: home)
        let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: .now),
                                    filter: .init(project: .project("demo")))
        let digest = ReportSourceStamp.digest(nil)
        let stamp = ReportSourceStamp(plan: digest, links: digest)
        var draft = DeliveryDraft()
        draft.external.summary = "对外稿"
        draft.team.summary = "内部一"
        func save(_ value: DeliveryDraft, snapshot: String? = nil) throws -> ReportEntry {
            let entry = ReportEntry(context: context, source: stamp, content: .delivery(value), snapshot: snapshot)
            session.stage(entry)
            try #require(session.flush(pin: true))
            return entry
        }
        var scoped = draft
        scoped.external.layout = .init(name: "交付", title: "进度", audience: .external,
                                       blocks: [.init(field: .results, heading: "成果")])
        let hidden = ReportEntry(context: context, source: stamp, content: .delivery(scoped), snapshot: "成果")
        scoped.external.summary = "修订不输出"
        let adjusted = ReportEntry(context: context, source: stamp, content: .delivery(scoped), snapshot: "成果")
        #expect(hidden.compared(to: adjusted).identical)
        let original = try save(draft, snapshot: draft.external.summary)
        draft.team.summary = "内部二"
        let current = try save(draft, snapshot: draft.external.summary)
        #expect(original.compared(to: current).identical)
        draft.external.summary = "对外修改"
        let changed = try save(draft)
        #expect(changed.manual == draft.external.summary)
        let restored = try session.restore(original.id)
        draft.external.summary = original.manual
        #expect(restored.content == .delivery(draft))
        draft.audience = .team
        draft.team.summary = ""
        let team = try save(draft)
        #expect(session.book?.latestManual == "")
        #expect(session.book?.visibleHistory.isEmpty == true)
        #expect(original.compared(to: team).previous.body.isEmpty)
        #expect(throws: (any Error).self) { try session.restore(original.id) }
    }
}
