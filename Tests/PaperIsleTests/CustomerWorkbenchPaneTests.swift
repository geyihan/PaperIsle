import Foundation
import Testing
@testable import PaperIsle

@Suite("客户工作台入口和刷新边界")
struct CustomerWorkbenchPaneTests {
    private enum Sample {
        static let folder = OmniCatalog.Folder(id: "a", name: "书店", parentID: nil)
        static let sister = OmniCatalog.Folder(id: "b", name: folder.name, parentID: nil)
        static let branch = OmniCatalog.Folder(id: "child", name: "童书", parentID: folder.id)
        static let project = OmniCatalog.Project(id: "event", name: "发布会", folderID: branch.id)
        static let zeroZone = "UTC", otherZone = "Asia/Shanghai"
        static let today = "2026-12-14"
    }
    private typealias S = Sample

    @Test("选择文件夹进入概览，项目和收件箱不会留下客户专属分区")
    func navigation() {
        for pane in CustomerWorkbenchPane.allCases {
            #expect(pane.selecting(.folder(S.folder.id)) == .overview)
            #expect(pane.selecting(.inbox) == .tasks)
            let next: CustomerWorkbenchPane = pane == .documents ? .documents : .tasks
            #expect(pane.selecting(.project(S.project.id)) == next)
            #expect(pane.selecting(nil) == next)
        }
        #expect(CustomerWorkbenchPane.allCases.filter(\.usesWorkbench) == [.overview, .projects, .pending, .deliveries])
    }

    @Test("项目仍在客户范围内时保留来源，移动至同名客户、目录丢失或客户清空时不继承")
    func customerAndSources() {
        let folder = CustomerWorkbenchLocation(folderID: S.folder.id, sources: .all)
        let global = CustomerWorkbenchLocation(folderID: nil, sources: .all)
        #expect(folder.sources == .all && global.sources == .omni)
        func catalog(_ project: OmniCatalog.Project) -> OmniCatalog {
            OmniCatalog(folders: [S.folder, S.sister, S.branch], projects: [project], taskIDs: [], parents: [:])
        }
        let current = catalog(S.project)
        let moved = catalog(.init(id: S.project.id, name: S.project.name, folderID: S.sister.id))
        #expect(folder.contains(S.project.id, catalog: current))
        #expect(!folder.contains(S.project.id, catalog: moved))
        #expect(!folder.contains(S.project.id, catalog: nil))
        #expect(!folder.contains("", catalog: current))
        #expect(!global.contains(S.project.id, catalog: current))
    }

    @Test("只复用同一客户、计划版本、来源、时区和时钟下未到期的数据")
    func revision() throws {
        let version = UUID(), clock = UUID()
        let now = try WeekPolicy.decode(S.today)
        let deadline = now.addingTimeInterval(OmniTodayIndex.afterDeadline)
        let zone = try #require(TimeZone(identifier: S.zeroZone))
        let other = try #require(TimeZone(identifier: S.otherZone))
        func key(_ id: String = S.folder.id, generation: UUID? = nil, sources: CustomerSources = .omni,
                 timeZone: TimeZone? = nil, tick: UUID? = nil) -> CustomerWorkbenchKey {
            .init(version: generation ?? version, folderID: id, sources: sources, zone: timeZone ?? zone,
                  clock: tick ?? clock)
        }
        let current = key()
        #expect(current.canReuse(key(), nextRefresh: deadline, now: now))
        #expect(!current.canReuse(key(), nextRefresh: deadline, now: deadline))
        #expect(!current.canReuse(nil, nextRefresh: deadline, now: now))
        let changed = [key(S.sister.id), key(generation: UUID()), key(sources: .all), key(timeZone: other), key(tick: UUID())]
        for previous in changed {
            #expect(!current.canReuse(previous, nextRefresh: deadline, now: now))
        }
    }
}
