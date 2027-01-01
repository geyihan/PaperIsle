import Foundation
import Testing
import IsleCore
@testable import IsleStorage
@testable import IsleMCP

@Suite("MCP 计划排期字段与提案来源")
struct PlanMetadataTests {
    private typealias Export = MCPAccess.PlanExport
    private typealias Snapshot = MCPAccess.PlanSnapshot
    private typealias Schedule = MCPAccess.PlanSchedule
    private typealias Capability = MCPAccess.PlanGrant.Capability
    private typealias Source = MCPAccess.ProposalSource

    private enum Field {
        static let project = "project_id", task = "task_id", completed = "completed"
        static let request = "request_id", accepted = "accepted", document = "document_id"
        static let day = "planned_day", time = "planned_time", due = "due_at", minutes = "estimated_minutes"
        static let content = "content", error = "isError", schema = "inputSchema", required = "required"
        static let properties = "properties", maxItems = "maxItems", extra = "additionalProperties"
        static let basic: Set<String> = [task, project, ToolResult.title, completed]
        static let schedule: Set<String> = [day, time, due, minutes]
    }

    private enum Sample {
        static let client = "排期测试", project = "整理资料", title = "核对引文"
        static let library = "测试知识库", folder = "可见目录", hidden = "其他资料"
        static let day = "2028-02-29", time = "15:30", due = "2028-03-02T04:15:00.000Z"
        static let minutes = 30, revised = 45, one = 1
        static let plan = Data("隔离计划样本".utf8), directoryMode = 0o700, fileMode = 0o600
        static var fields: Object {
            [Field.day: day, Field.time: time, Field.due: due, Field.minutes: minutes]
        }
        static var invalid: [Object] {
            [
                [Field.day: ""], [Field.day: NSNull()], [Field.day: "2027-02-29"], [Field.day: "2028-2-7"],
                [Field.time: time], [Field.day: day, Field.time: "24:00"], [Field.day: day, Field.time: "09:60"],
                [Field.due: "2028-02-29T11:15:00"], [Field.due: "2028-02-30T12:00:00Z"],
                [Field.day: day, Field.time: time, Field.due: "2028-02-27T11:15:00Z"],
                [Field.minutes: true], [Field.minutes: Double(minutes)], [Field.minutes: Int.max],
                [Field.minutes: Int.zero], [Field.minutes: NSNull()], [Field.minutes: String(minutes)],
                [ToolResult.sources: [Object]()], [ToolResult.sources: NSNull()]
            ]
        }
    }

    private struct Host {
        let registry: MCPAccess.Registry
        let client: MCPAccess.Client
        let key: MCPAccess.Key
        let project = UUID()

        func grant(_ rights: [Capability], schedule: Schedule? = nil) throws -> Snapshot {
            let section = Export.Project(id: project, title: Sample.project, summary: nil)
            var rows = [Export.Row]()
            if rights.contains(.tasks) {
                rows.append(.init(id: UUID(), project: project, title: Sample.title,
                                  completed: false, schedule: schedule))
                rows.append(.init(id: UUID(), project: project, title: Sample.hidden, completed: true))
            }
            return try registry.publishPlan(Export(projects: [section], tasks: rows), capabilities: rights,
                                            for: client, replacing: registry.planSlot(for: client))
        }

        func pending() throws -> [MCPAccess.PlanProposal] {
            try registry.pendingProposals(for: client, at: registry.planSlot(for: client))
        }

        @discardableResult
        func call(_ tool: PlanTool, _ snapshot: Snapshot, fields: Object = [:],
                  id: UUID = UUID(), denied: Bool = false) throws -> Object {
            var input = fields
            input[ToolResult.revision] = snapshot.grant.generation.uuidString
            input[Field.project] = project.uuidString
            if tool == .propose {
                input[Field.request] = id.uuidString
                input[ToolResult.title] = Sample.title
            }
            let request = try registry.authorize(key)
            try request.pinPlan()
            let response = tool.serve(input, access: request)
            try #require(response[Field.error] as? Bool == denied)
            let text = try #require((response[Field.content] as? [Object])?.first?[ToolResult.text] as? String)
            if denied {
                #expect(!text.contains(Sample.title) && !text.contains(Sample.day) && !text.contains(Sample.due))
                return [:]
            }
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
        }
    }

    private func isolated(_ run: (Host) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: Sample.directoryMode])
        defer { try? fs.removeItem(at: home) }
        let plan = home.appending(path: Policy.PlanSource.file)
        try Sample.plan.write(to: plan)
        try fs.setAttributes([.posixPermissions: Sample.fileMode], ofItemAtPath: plan.path)
        let registry = MCPAccess.Registry(home: home)
        let issue = try registry.issue(name: Sample.client)
        let key = try #require(MCPAccess.Key(issue.token))
        try run(Host(registry: registry, client: issue.client, key: key))
        #expect(try Data(contentsOf: plan) == Sample.plan)
    }

    @Test("只有任务与排期共同授权才返回已设置的排期，缩小授权后旧版本失效")
    func scheduleRights() throws {
        try isolated { host in
            let schedule = try Schedule(plannedDay: Sample.day, plannedTime: Sample.time,
                                        dueAt: Sample.due, estimatedMinutes: Sample.minutes)
            #expect(throws: Problem.self) { _ = try host.grant([.schedule]) }
            #expect(throws: Problem.self) { _ = try host.grant([.tasks], schedule: schedule) }
            let allowed = try host.grant([.tasks, .schedule], schedule: schedule)
            let page = try host.call(.tasks, allowed)
            let rows = try #require(page[ToolResult.items] as? [Object])
            let first = try #require(rows.first)
            #expect(Set(first.keys) == Field.basic.union(Field.schedule))
            #expect(first[Field.day] as? String == Sample.day)
            #expect(first[Field.time] as? String == Sample.time)
            #expect(first[Field.due] as? String == Sample.due)
            #expect(first[Field.minutes] as? Int == Sample.minutes)
            let last = try #require(rows.last)
            #expect(Set(last.keys) == Field.basic)
            let restricted = try host.grant([.tasks])
            try host.call(.tasks, allowed, denied: true)
            let basic = try host.call(.tasks, restricted)
            let results = try #require(basic[ToolResult.items] as? [Object])
            #expect(results.count == rows.count && results.allSatisfy { Set($0.keys) == Field.basic })
            try host.call(.propose, restricted, fields: Sample.fields, denied: true)
        }
    }

    @Test("排期和资料来源为可选参数，原有单行提案仍有效")
    func declaration() throws {
        let spec = try #require(PlanTool.propose.definition[Field.schema] as? Object)
        let required = try #require(spec[Field.required] as? [String])
        let properties = try #require(spec[Field.properties] as? Object)
        #expect(Set(required) == [Field.project, Field.request, ToolResult.revision, ToolResult.title])
        #expect(Set(properties.keys) == Set(required).union(Field.schedule).union([ToolResult.sources]))
        let sources = try #require(properties[ToolResult.sources] as? Object)
        #expect(sources[Field.maxItems] as? Int == Source.limit)
        #expect(spec[Field.extra] as? Bool == false)
        try isolated { host in
            let grant = try host.grant([.proposals])
            try host.call(.propose, grant)
            let original = try #require(try host.pending().first)
            #expect(original.schedule == nil && original.sources == nil)
        }
    }

    @Test("只授予提案也能提交排期，非法字段不落盘，重复请求不能篡改排期")
    func proposalReplay() throws {
        try isolated { host in
            let grant = try host.grant([.proposals])
            for invalid in Sample.invalid {
                try host.call(.propose, grant, fields: invalid, denied: true)
            }
            #expect(try host.pending().isEmpty)
            let id = UUID()
            let result = try host.call(.propose, grant, fields: Sample.fields, id: id)
            #expect(Set(result.keys) == [Field.request, Field.accepted])
            #expect(result[Field.accepted] as? Bool == true && result[Field.request] as? String == id.uuidString)
            try host.call(.propose, grant, fields: Sample.fields, id: id)
            var changed = Sample.fields
            changed[Field.minutes] = Sample.revised
            try host.call(.propose, grant, fields: changed, id: id, denied: true)
            try host.call(.tasks, grant, denied: true)
            let pending = try host.pending()
            let metadata = try #require(pending.first?.schedule)
            #expect(pending.count == Sample.one && pending.first?.id == id)
            #expect(metadata.plannedDay == Sample.day && metadata.plannedTime == Sample.time)
            #expect(metadata.estimatedMinutes == Sample.minutes && metadata.dueAt == Sample.due)
        }
    }

    @Test("提案只能引用当前授权目录内的确切资料版本，来源不出现在回执")
    func scopedSources() throws {
        try isolated { seed in
            let folder = LibraryFolder(name: Sample.folder)
            let doc = Document(title: Sample.title, body: Sample.project, folderID: folder.id)
            let hidden = Document(title: Sample.hidden, body: Sample.hidden)
            let root = seed.registry.home.appending(path: Sample.library)
            var book = try LibraryStore.create(at: root, name: Sample.library)
            book = try LibraryStore.organize(.create(folder), in: book)
            book = try LibraryStore.save(doc, in: book)
            book = try LibraryStore.save(hidden, in: book)
            try seed.registry.allow(book, for: seed.client, folderIDs: [folder.id])
            let client = try #require(try seed.registry.catalog().clients.first)
            let host = Host(registry: seed.registry, client: client, key: seed.key)
            let snapshot = try host.grant([.proposals])
            let source: Object = [ToolResult.library: book.id.uuidString, Field.document: doc.id.uuidString,
                                  ToolResult.revision: book.revision.uuidString]
            var outside = source, stale = source, extra = source
            outside[Field.document] = hidden.id.uuidString
            stale[ToolResult.revision] = UUID().uuidString
            extra[ToolResult.title] = Sample.title
            for invalid in [[outside], [stale], [extra], [source, source],
                            Array(repeating: source, count: Source.limit + Sample.one)] {
                try host.call(.propose, snapshot, fields: [ToolResult.sources: invalid], denied: true)
            }
            #expect(try host.pending().isEmpty)
            var fields = Sample.fields
            fields[ToolResult.sources] = [source]
            let id = UUID()
            let receipt = try host.call(.propose, snapshot, fields: fields, id: id)
            #expect(Set(receipt.keys) == [Field.request, Field.accepted])
            try host.call(.propose, snapshot, fields: Sample.fields, id: id, denied: true)
            let proposal = try #require(try host.pending().first)
            let expected = Source(library: book.id, document: doc.id, revision: book.revision)
            #expect(proposal.sources == [expected] && proposal.schedule != nil)
        }
    }
}
