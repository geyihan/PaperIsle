import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("计划排期校验和存档兼容")
struct MCPPlanScheduleTests {
    private typealias Schedule = MCPAccess.PlanSchedule
    private typealias Proposal = MCPAccess.PlanProposal
    private typealias Row = MCPAccess.PlanExport.Row

    private enum Sample {
        static let day = "2028-02-29", clock = "15:30", due = "2028-02-29T23:30:00+08:00"
        static let utc = "2028-02-29T15:30:00.000Z", hour = 15, minute = 30
        static let outside = "2028-02-29T15:29:59Z", title = "检查草稿"
        static let zone = "America/Los_Angeles"
        static let ambiguous = [("2026-03-08", "02:30"), ("2026-11-01", "01:30")]
        static let invalidDays = ["", "1899-12-31", "4001-01-01", "2027-02-29", "2028-2-29", "２０２８-02-29"]
        static let invalidTimes = ["", "9:00", "24:00", "02:60", "09:00\n"]
        static let invalidJSON = ["{}", #"{"plannedDay":null,"estimatedMinutes":1}"#,
                                  #"{"estimatedMinutes":true}"#, #"{"plannedTime":"14:00"}"#]
    }

    @Test("拒绝空排期、越界时间、非法民用日和不完整的存档")
    func invalidFields() throws {
        #expect(throws: Problem.self) { try Schedule() }
        #expect(throws: Problem.self) { try Schedule(plannedTime: Sample.clock) }
        for day in Sample.invalidDays {
            #expect(throws: Problem.self) { try Schedule(plannedDay: day) }
        }
        for clock in Sample.invalidTimes {
            #expect(throws: Problem.self) { try Schedule(plannedDay: Sample.day, plannedTime: clock) }
        }
        for minutes in [Int.min, .zero, Int.max] {
            #expect(throws: Problem.self) { try Schedule(estimatedMinutes: minutes) }
        }
        for minutes in [Schedule.estimates.lowerBound, Schedule.estimates.upperBound] {
            #expect(try Schedule(estimatedMinutes: minutes).estimatedMinutes == minutes)
        }
        for json in Sample.invalidJSON {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(Schedule.self, from: Data(json.utf8)) }
        }
    }

    @Test("排期按本机日历解析，截止时间保留绝对时刻，夏令时异常需要重新核对")
    func civilTime() throws {
        let zone = try #require(TimeZone(identifier: Sample.zone))
        let schedule = try Schedule(plannedDay: Sample.day, plannedTime: Sample.clock, dueAt: Sample.due)
        let result = try schedule.resolved(in: .gmt)
        #expect(result.hour == Sample.hour && result.minute == Sample.minute)
        #expect(result.due.map(MCPTime.format) == Sample.utc)
        let past = try Schedule(plannedDay: Sample.day, plannedTime: Sample.clock, dueAt: Sample.outside)
        #expect(throws: Problem.self) { try past.resolved(in: .gmt) }
        for (day, clock) in Sample.ambiguous {
            let civil = try Schedule(plannedDay: day, plannedTime: clock)
            let data = try JSONEncoder().encode(civil)
            let decoded = try JSONDecoder().decode(Schedule.self, from: data)
            #expect(try decoded.resolved(in: .gmt).day != nil)
            #expect(throws: Problem.self) { try decoded.resolved(in: zone) }
        }
    }

    @Test("旧提案摘要和快照行仍使用原有字节，缺失的排期和来源保持为空")
    func legacyBytes() throws {
        struct LegacyProposal: Encodable {
            let id = UUID(), project = UUID(), revision = UUID(), title = Sample.title
        }
        struct LegacyRow: Encodable {
            let id = UUID(), project = UUID(), title = Sample.title, completed = false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let original = try encoder.encode(LegacyProposal())
        let proposal = try JSONDecoder().decode(Proposal.self, from: original)
        #expect(proposal.schedule == nil && proposal.sources == nil)
        #expect(try encoder.encode(proposal) == original)
        let bytes = try encoder.encode(LegacyRow())
        let row = try JSONDecoder().decode(Row.self, from: bytes)
        #expect(row.schedule == nil)
        #expect(try encoder.encode(row) == bytes)
    }

    @Test("旧授权保持原样，存储层也拒绝截止时间早于计划日的新增提案")
    func legacyGrant() throws {
        struct LegacyGrant: Encodable {
            let schema = 1, clientID = UUID(), clientRevision = UUID(), generation = UUID()
            let projects = [UUID()], capabilities = ["proposals", "tasks"]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let original = try encoder.encode(LegacyGrant())
        let grant = try JSONDecoder().decode(MCPAccess.PlanGrant.self, from: original)
        #expect(!grant.capabilities.contains(.schedule))
        #expect(try encoder.encode(grant) == original)
        let project = try #require(grant.projects.first)
        let schedule = try Schedule(plannedDay: Sample.day, dueAt: "2028-02-26T23:30:00Z")
        let proposal = try Proposal(id: UUID(), revision: grant.generation, project: project,
                                    title: Sample.title, schedule: schedule)
        var inbox = try MCPAccess.PlanInbox(grant: grant)
        #expect(throws: Problem.self) { try inbox.submit(proposal, grant: grant) }
        #expect(inbox.entries.isEmpty)
    }
}
