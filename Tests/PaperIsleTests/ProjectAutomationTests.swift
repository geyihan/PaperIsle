#if DEBUG
import Foundation
import JavaScriptCore
import Testing
import os
import IsleCore
@testable import PaperIsle

@Suite("原生项目创建仅使用隔离模拟宿主", .serialized)
@MainActor
struct ProjectAutomationTests {
    private typealias Bridge = ProjectAutomation
    private static let chain = ["target", "parent"]
    private static let name = #"交付 "样例" \ ' + (throwing()) + '"#
    private static let customer = OmniCustomerScope(folderID: "parent")

    private nonisolated static func snapshot(created: String? = nil, target: String = "target",
                                             renamed: Bool = false) throws -> Data {
        typealias Row = [String: Any]
        let folders: [Row] = [
            ["id": "parent", "name": "客户", "parentID": NSNull()],
            ["id": "target", "name": renamed ? "已改名" : "目录", "parentID": "parent"]
        ]
        var projects: [Row] = [
            ["id": "old", "name": "Existing", "folderID": "target", "status": "active", "repeating": false]
        ]
        if let created {
            projects.append(["id": "created", "name": created, "folderID": target,
                             "status": "active", "repeating": false])
        }
        return try JSONSerialization.data(withJSONObject: [
            "folderCount": folders.count, "folders": folders, "projectCount": projects.count,
            "projects": projects, "tagCount": 0, "tags": [], "count": 0, "items": []
        ] as Row)
    }

    private func seed(_ model: Workspace) async throws {
        let reader = OmniPlanReader(transport: { try Self.snapshot() })
        let snapshot = try await reader.readSnapshot()
        try model.plans.mergeSnapshot(snapshot, links: [])
    }

    /// JavaScriptCore receives only these local objects, never an application
    /// bridge. Passing the argument as a dictionary also exercises escaping.
    private nonisolated static func simulate(_ code: String, input: Data, prelude: String = "") throws -> Data {
        let context = try #require(JSContext())
        context.evaluateScript("""
            const parent = {id:{primaryKey:"parent"}, name:"客户", parent:null}
            const target = {id:{primaryKey:"target"}, name:"目录", parent:parent}
            const flattenedFolders = [parent,target]
            const flattenedProjects = [{id:{primaryKey:"old"}, name:"Existing", parentFolder:target}]
            function Project(name, folder) {
                this.name = name
                this.parentFolder = folder
                this.id = {primaryKey:"created"}
            }
            """)
        if !prelude.isEmpty { context.evaluateScript(prelude) }
        context.evaluateScript(code)
        let request = try JSONSerialization.jsonObject(with: input)
        let create = try #require(context.objectForKeyedSubscript("createProject"))
        let reply = try #require(create.call(withArguments: [request])?.toString())
        try #require(context.exception == nil)
        return Data(reply.utf8)
    }

    @Test func onlyExplicitSimulationCanCreateOneProjectAfterFreshDirectoryRead() async throws {
        try await SOPFixture.run { model, _ in
            try await seed(model)
            #expect(!Bridge.unavailable.isEmpty)
            let prepared = try Bridge.prepare(name: Self.name, folderIDs: Self.chain,
                                              customer: Self.customer, model: model)
            let name = Self.name
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            let bridge = Bridge.Simulation(read: {
                let initial = calls.withLock { events in events.append("read"); return events.count == 1 }
                return try Self.snapshot(created: initial ? nil : name)
            }, create: { program, bytes in
                calls.withLock { $0.append("create") }
                #expect(!program.contains(name))
                let payload = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                #expect(payload["name"] as? String == name)
                #expect(!String(decoding: bytes, as: UTF8.self).contains("示例 SOP"))
                for change in ["target.parent = null", "target.name = '同一标识的新目录'",
                               "flattenedProjects[0].name = 'Existing'; target.id.primaryKey = 'elsewhere'"] {
                    let rejection = try Self.simulate(program, input: bytes, prelude: change)
                    #expect(try JSONDecoder().decode([String: Bool].self, from: rejection) == ["rejected": true])
                }
                return try Self.simulate(program, input: bytes)
            })
            let result = try await Bridge.confirm(prepared, in: model, simulated: bridge)
            #expect(result.id == "created" && result.path == ["客户", "目录", name])
            #expect(model.plans.catalog?.projects.count == 2 && !model.omniRefresh.requiresRefresh)
            #expect(try OmniWriteCheckpoint(home: model.files.home).pending() == nil)
            await #expect(throws: (any Error).self) {
                try await Bridge.confirm(prepared, in: model, simulated: bridge)
            }
            #expect(calls.withLock { $0 } == ["read", "create", "read"])
        }
    }

    @Test func invalidNamesAncestryScopeAndDuplicatesNeverAdmitAnOperation() async throws {
        try await SOPFixture.run { model, _ in
            try await seed(model)
            for invalid in ["", " ", "existing", "无效\n名称", String(repeating: "文", count: PlanPolicy.maxFacet + 1)] {
                #expect(throws: (any Error).self) {
                    try Bridge.prepare(name: invalid, folderIDs: Self.chain, customer: nil, model: model)
                }
            }
            for invalid in [[], [""], ["target"], ["target", "target"], ["parent", "target"], ["missing"]] {
                #expect(throws: (any Error).self) {
                    try Bridge.prepare(name: Self.name, folderIDs: invalid, customer: nil, model: model)
                }
            }
            for customer in [OmniCustomerScope(folderID: "absent"), .init(folderID: "parent", projectID: "old"),
                             .init(folderID: "parent", tagID: "tag")] {
                #expect(throws: (any Error).self) {
                    try Bridge.prepare(name: Self.name, folderIDs: Self.chain, customer: customer, model: model)
                }
            }
            var preferences = model.plans.preferences
            preferences.workScope = .init(includedFolders: ["target"])
            try model.plans.configure(preferences)
            #expect(throws: (any Error).self) {
                try Bridge.prepare(name: Self.name, folderIDs: ["parent"], customer: nil, model: model)
            }
            #expect(try OmniWriteCheckpoint(home: model.files.home).pending() == nil)
        }
    }

    @Test(arguments: [false, true])
    func revokedAccessOrPreflightDirectoryDriftStopsBeforeSending(revoke: Bool) async throws {
        try await SOPFixture.run { model, _ in
            try await seed(model)
            let prepared = try Bridge.prepare(name: Self.name, folderIDs: Self.chain, customer: nil, model: model)
            if revoke { try LocalState(examples: false).save(to: model.files.settings) }
            let bridge = Bridge.Simulation(read: { try Self.snapshot(renamed: true) }, create: { _, _ in
                Issue.record("失效后不得发送创建请求")
                return Data()
            })
            await #expect(throws: (any Error).self) {
                try await Bridge.confirm(prepared, in: model, simulated: bridge)
            }
            #expect(try OmniWriteCheckpoint(home: model.files.home).pending() == nil)
            #expect(!model.omniRefresh.requiresRefresh)
        }
    }

    @Test(arguments: ["lost", "old", "wrongFolder", "partial"])
    func ambiguousOrMismatchedReadbackDoesNotCommitOrRetry(scenario: String) async throws {
        try await SOPFixture.run { model, _ in
            try await seed(model)
            let version = model.plans.generation
            let prepared = try Bridge.prepare(name: Self.name, folderIDs: Self.chain, customer: nil, model: model)
            let writes = OSAllocatedUnfairLock(initialState: 0)
            let name = Self.name
            let bridge = Bridge.Simulation(read: {
                if writes.withLock({ $0 }) == 0 { return try Self.snapshot() }
                if scenario == "partial" { return Data("{}".utf8) }
                return try Self.snapshot(created: name, target: "parent")
            }, create: { _, _ in
                writes.withLock { $0 += 1 }
                if scenario == "lost" { throw CancellationError() }
                return Data((scenario == "old" ? #"{"id":"old"}"# : #"{"id":"created"}"#).utf8)
            })
            for _ in 0..<2 {
                await #expect(throws: (any Error).self) {
                    try await Bridge.confirm(prepared, in: model, simulated: bridge)
                }
            }
            #expect(writes.withLock { $0 } == 1)
            #expect(model.plans.generation == version && model.omniRefresh.requiresRefresh)
            #expect(try OmniWriteCheckpoint(home: model.files.home).pending() != nil)
        }
    }
}
#endif
