import Foundation
import Testing
import os
@testable import PaperIsle

@Suite("串行桥接与定时指纹")
struct OmniAutomationTests {
    @Test("共享队列重叠为零，撤销的排队动作不调用脚本")
    func serial() async throws {
        let state = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0))
        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await OmniAutomation.perform {
                        state.withLock { $0.active += 1; $0.peak = max($0.peak, $0.active) }
                        Thread.sleep(forTimeInterval: 0.01)
                        state.withLock { $0.active -= 1 }
                        return Data()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(state.withLock { $0.peak } == 1)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await OmniAutomation.perform {
                Issue.record("已取消的请求仍执行")
                return Data()
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let next = try await OmniAutomation.perform { Data() }
        #expect(next.isEmpty)
    }

    @MainActor @Test("排队后撤权再启用也必须重新确认，其他扩展开关不影响请求")
    func invalidatedPermitNeverSends() async throws {
        let sync = OmniRefreshController { _ in throw CancellationError() }
        var prefs = OmniActionFixture.enabled
        sync.configure(prefs, foreground: true, blocked: false)
        let original = sync.permit
        prefs.set(.appleIntelligence, enabled: true)
        sync.configure(prefs, foreground: true, blocked: false)
        #expect(original.current)
        sync.configure(.init(), foreground: true, blocked: false)
        sync.configure(prefs, foreground: true, blocked: false)
        #expect(!original.current && sync.permit.current)
        await #expect(throws: TaskNotCreated.self) {
            try await original.scoped {
                try await OmniAutomation.perform {
                    Issue.record("旧授权不得启动脚本")
                    return Data()
                }
            }
        }
        let valid = sync.permit
        let result = try await valid.scoped { try await OmniAutomation.perform { Data() } }
        #expect(result.isEmpty)
        sync.stop()
        #expect(!valid.current)
    }

    @MainActor @Test("仅短周期后台可跳过一次。手动读、写入核对和本机变更不得沿用旧指纹")
    func polling() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        var prefs = ExtensionPreferences()
        prefs.set(.omniFocus, enabled: true)
        try prefs.setRefresh(.five)
        let window = OmniPollingWindow()
        let fixture = #"""
        {"folderCount":0,"folders":[],"projectCount":0,"projects":[],"tagCount":0,"tags":[],
        "count":1,"items":[{"id":"task1","title":"测试","status":"open","project":null,"tags":[],
        "planned":null,"due":null,"completed":null,"parentID":null,"displayOnly":false,
        "completionState":{"repeating":false,"past":false,"modified":1800000000000}}]}
        """#
        let source = """
        function run() {
            const flattenedFolders=[], flattenedProjects=[], flattenedTags=[]
            const flattenedTasks=[{project:null,containingProject:null, modified:new Date(1800000000000)}]
            return \(OmniPollingHint.query)
        }
        """
        let hint = try JSONDecoder().decode(OmniPollingHint.self,
            from: OmniFocusScript.run(Data("{}".utf8), source: source))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let reader = OmniPlanReader { reads.withLock { $0 += 1 }; return Data(fixture.utf8) }
        func run(_ trigger: OmniPlanSync.Trigger = .automatic, verify: Bool = false) async throws {
            _ = try await OmniPlanSync.run(trigger, store: store, preferences: { prefs }, reader: reader,
                verifyingWrite: verify, polling: window, probe: { hint }, links: { [] })
        }
        try await run()
        let revision = store.generation
        try await run()
        #expect(store.generation == revision)
        #expect(reads.withLock { $0 } == 1)
        try await run()
        try await run(.manual)
        try await run()
        try await run(verify: true)
        #expect(reads.withLock { $0 } == 5)
        window.record(revision)
        #expect(!window.consume(store.generation))
    }
}
