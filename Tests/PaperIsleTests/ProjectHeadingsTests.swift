import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("项目内分节规则")
struct ProjectHeadingsTests {
    private typealias Sections = ProjectHeadings
    private enum F {
        static let project = "练习", other = "摘录", first = "准备", second = "Review", third = "归档"
        static let task = "整理笔记", invalidProject = "bad id"
        static let unit = "题", boundary = String(repeating: unit, count: Sections.titleLimit)
        static let invalidNames = ["", "  ", "两\n行", "制\t表", Sections.unassignedTitle, boundary + unit]
    }

    private let project: PlanFacet
    private let other: PlanFacet
    private let task: PlanItem

    init() throws {
        project = try .local(F.project)
        other = try .local(F.other)
        task = PlanItem(title: F.task, project: project)
    }

    @Test("跨项目交错创建后只在本项目移动，改名保留标识和成员")
    func orderAndIdentity() throws {
        let original = try Sections().applying(.create(F.first, member: task.reviewIdentity), in: project.id)
            .applying(.create(F.first, member: nil), in: other.id)
            .applying(.create(F.second, member: nil), in: project.id)
            .applying(.create(F.second, member: nil), in: other.id)
        let first = try #require(original.heading(for: task))
        let second = try #require(original.headings(in: project.id).last)
        let moved = try original.applying(.move(first.id, .down), in: project.id)
        #expect(moved.headings(in: project.id).map(\.id) == [second.id, first.id])
        #expect(moved.headings(in: other.id) == original.headings(in: other.id))
        let restored = try moved.applying(.move(first.id, .up), in: project.id)
        #expect(restored == original)
        let renamed = try moved.applying(.rename(first.id, F.third), in: project.id)
        #expect(renamed.heading(for: task)?.id == first.id)
        #expect(renamed.heading(for: task)?.title == F.third)
        #expect(renamed.headings(in: other.id) == original.headings(in: other.id))
        let decoded = try JSONDecoder().decode(Sections.self, from: JSONEncoder().encode(renamed))
        #expect(decoded == renamed)
        #expect(decoded.heading(for: task)?.members == [task.reviewIdentity])
    }

    @Test("拒绝越界、失效和跨项目操作")
    func invalidEdits() throws {
        let value = try Sections().applying(.create(F.first, member: task.reviewIdentity), in: project.id)
            .applying(.create(F.second, member: nil), in: other.id)
        let first = try #require(value.heading(for: task))
        let foreign = try #require(value.headings(in: other.id).first)
        let denied: [Sections.Edit] = [
            .move(first.id, .up), .move(first.id, .down), .move(foreign.id, .up),
            .rename(foreign.id, F.third), .delete(foreign.id), .delete(UUID()),
            .assign(task.reviewIdentity, to: foreign.id), .assign(task.reviewIdentity, to: UUID())
        ]
        for edit in denied {
            #expect(throws: Problem.self) { try value.applying(edit, in: project.id) }
        }
        #expect(throws: Problem.self) { try value.applying(.assign(task.reviewIdentity, to: foreign.id), in: other.id) }
        #expect(throws: Problem.self) { try value.applying(.assign(task.reviewIdentity, to: nil), in: other.id) }
        #expect(throws: Problem.self) { try value.applying(.create(F.first, member: nil), in: F.invalidProject) }
        var relocated = task
        relocated.project = other
        #expect(value.heading(for: relocated) == nil)
    }

    @Test("创建时迁移、手动调组、清空及删除都不会留下重复成员")
    func transfer() throws {
        let member = task.reviewIdentity
        let initial = try Sections().applying(.create(F.first, member: member), in: project.id)
        let first = try #require(initial.heading(for: task))
        let moved = try initial.applying(.create(F.second, member: member), in: project.id)
        let second = try #require(moved.heading(for: task))
        #expect(second.id != first.id && second.title == F.second)
        #expect(moved.headings.flatMap(\.members) == [member])
        let back = try moved.applying(.assign(member, to: first.id), in: project.id)
        #expect(back.heading(for: task) == first)
        #expect(back.headings.flatMap(\.members) == [member])
        let cleared = try back.applying(.assign(member, to: nil), in: project.id)
        #expect(cleared.heading(for: task) == nil && cleared.headings.flatMap(\.members).isEmpty)
        #expect(cleared.headings.map(\.id) == [first.id, second.id])
        let removed = try moved.applying(.delete(second.id), in: project.id)
        #expect(removed.heading(for: task) == nil && removed.headings.map(\.id) == [first.id])
    }

    @Test("新建和改名共用单行、长度、重名和保留字校验")
    func names() throws {
        let value = try Sections().applying(.create(F.boundary, member: task.reviewIdentity), in: project.id)
            .applying(.create(F.second, member: nil), in: project.id)
        let heading = try #require(value.heading(for: task))
        #expect(heading.title == F.boundary)
        for name in F.invalidNames + [F.second.lowercased()] {
            #expect(throws: Problem.self) { try value.applying(.create(name, member: nil), in: project.id) }
            #expect(throws: Problem.self) { try value.applying(.rename(heading.id, name), in: project.id) }
        }
    }

    @Test("分节按自定义顺序展示，节内保留输入顺序，未分节置底，跳过空节")
    func stableGroups() throws {
        let peer = PlanItem(title: F.task, project: project)
        let later = PlanItem(title: F.task, project: project)
        let free = PlanItem(title: F.task, project: project)
        let base = try Sections().applying(.create(F.first, member: task.reviewIdentity), in: project.id)
            .applying(.create(F.second, member: nil), in: project.id)
            .applying(.create(F.third, member: later.reviewIdentity), in: project.id)
        let first = try #require(base.heading(for: task))
        let value = try base.applying(.assign(peer.reviewIdentity, to: first.id), in: project.id)
        let foreign = PlanItem(title: F.task, project: other)
        let groups = value.groups([free, later, peer, foreign, task], in: project.id, item: \.self)
        #expect(groups.map { $0.heading?.title } == [F.first, F.third, nil])
        #expect(groups.map { $0.rows } == [[peer, task], [later], [free]])
        let filtered = value.groups([peer], in: project.id, item: \.self)
        #expect(filtered.map { $0.rows } == [[peer]])
        #expect(value.groups([PlanItem](), in: project.id, item: \.self).isEmpty)
    }

    private struct Archive: Encodable {
        struct Record: Encodable {
            var id = UUID()
            let projectID: String
            var title: String
            var members: [UUID]
        }
        let headings: [Record]
    }

    @Test("解码拒绝重复标识、同项目重名、重复归属及超量分节")
    func damagedArchive() throws {
        let entry = Archive.Record(projectID: project.id, title: F.first, members: [task.reviewIdentity])
        let sameID = Archive.Record(id: entry.id, projectID: other.id, title: F.second, members: [])
        let sameTitle = Archive.Record(projectID: project.id, title: F.first, members: [])
        let sameTask = Archive.Record(projectID: other.id, title: F.second, members: entry.members)
        let repeated = Archive.Record(projectID: project.id, title: F.first, members: entry.members + entry.members)
        let limit = (0..<PlanPolicy.maxPreferences).map {
            Archive.Record(projectID: project.id, title: String($0), members: [])
        }
        let full = try JSONDecoder().decode(Sections.self, from: JSONEncoder().encode(Archive(headings: limit)))
        #expect(throws: Problem.self) { try full.applying(.create(F.first, member: nil), in: project.id) }
        for records in [[entry, sameID], [entry, sameTitle], [entry, sameTask], [repeated], limit + [entry]] {
            let data = try JSONEncoder().encode(Archive(headings: records))
            #expect(throws: (any Error).self) { try JSONDecoder().decode(Sections.self, from: data) }
        }
    }

    @Test("成员容量对所有项目合计执行，达到上限仍可移动已有成员")
    func membershipLimit() throws {
        let members = (0..<PlanPolicy.maxItems).map { _ in UUID() }
        let full = Archive.Record(projectID: project.id, title: F.first, members: members)
        let empty = Archive.Record(projectID: project.id, title: F.second, members: [])
        let extra = Archive.Record(projectID: other.id, title: F.first, members: [UUID()])
        let data = try JSONEncoder().encode(Archive(headings: [full, empty]))
        let sections = try JSONDecoder().decode(Sections.self, from: data)
        let member = try #require(members.last)
        let changed = try sections.applying(.assign(member, to: empty.id), in: project.id)
        #expect(changed.headings.last?.members == [member])
        #expect(throws: Problem.self) { try changed.applying(.assign(UUID(), to: empty.id), in: project.id) }
        let excess = try JSONEncoder().encode(Archive(headings: [full, extra]))
        #expect(throws: (any Error).self) { try JSONDecoder().decode(Sections.self, from: excess) }
    }
}
