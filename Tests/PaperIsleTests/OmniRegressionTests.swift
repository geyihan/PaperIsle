import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor @Suite("OmniFocus 交互和容量回归")
struct OmniRegressionTests {
    typealias F = OmniActionFixture

    @Test func layoutsDoNotReadOrWriteExternalData() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let store = model.plans
        let long = F.row.replacingOccurrences(of: "测试", with: String(repeating: "交付检查", count: 30))
        try store.mergeSnapshot(try await F.reader([long]).readSnapshot(), links: [])
        let day = try #require(DayRoutineModel.targetDate(for: .tomorrow, today: F.start))
        let batch = try OmniBatch(choices: store.items.map { ($0, day) }, filter: .init(), store: store)
        let version = store.generation
        for mode in [ColorScheme.light, .dark] {
            let preview = OmniBatchPreview(model: model, batch: batch, hierarchy: .empty) { _ in
                Issue.record("意外写入")
            }
            let morning = DayMorningSheet(model: model, store: store, today: day, filter: .init(), busy: []) { _ in }
            let evening = DayEveningSheet(model: model, store: store, today: F.start, filter: .init(),
                                           canOpenWorkDay: false, openWorkDayReport: {}) { _ in }
            for view in [AnyView(preview), AnyView(morning), AnyView(evening)] {
                let host = NSHostingView(rootView: view.environment(\.colorScheme, mode))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.width > .zero && host.fittingSize.width <= PlannerLayout.min.width)
                #expect(host.fittingSize.height.isFinite && host.fittingSize.height > .zero)
            }
        }
        #expect(!model.omniEnabled && store.generation == version && !model.omniWrites.busy)
    }

    @Test func fullBatchRemainsBounded() async throws {
        let rows = (0...OmniBatch.Policy.limit).map {
            $0 == .zero ? F.row : F.row.replacingOccurrences(of: "item", with: "sample\($0)")
        }
        try await F.isolated(rows) { store, _, _ in
            let day = try #require(DayRoutineModel.targetDate(for: .tomorrow, today: F.start))
            let batch = try OmniBatch(choices: store.items.map { ($0, day) }, filter: .init(), store: store)
            #expect(throws: Problem.self) { try batch.selected(Set(store.items.map(\.id)), store: store) }
            let selected = Set(store.items.prefix(OmniBatch.Policy.limit).map(\.id))
            let ready = try batch.selected(selected, store: store)
            #expect(ready.count == OmniBatch.Policy.limit)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            let payload = try encoder.encode(ready)
            #expect(payload.count <= OmniFocusScript.inputLimit)
            #expect(!String(decoding: payload, as: UTF8.self).contains("测试"))
        }
    }
}
