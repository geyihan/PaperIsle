import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("会议行动项的项目和标签选择")
struct MeetingProjectFieldsTests {
    private enum Sample {
        static let first = OmniCatalog.Folder(id: "first", name: "示例客户", parentID: nil)
        static let second = OmniCatalog.Folder(id: "second", name: first.name, parentID: nil)
        static let child = OmniCatalog.Folder(id: "child", name: "子目录", parentID: first.id)
        static let empty = OmniCatalog.Folder(id: "empty", name: "空目录", parentID: nil)
        static let missing = "missing"
        static let primary = project("primary", in: first)
        static let sibling = project("sibling", in: second)
        static let nested = project("nested", in: child)
        static let group = PlanFacet(id: "group", path: ["阶段"])
        static let draft = PlanFacet(id: "draft", path: group.path + ["草稿"])
        static let review = PlanFacet(id: "review", path: group.path + ["复核"])
        static let other = PlanFacet(id: "other", path: ["跟进"])

        static func project(_ id: String, in folder: OmniCatalog.Folder) -> OmniCatalog.Project {
            var result = OmniCatalog.Project(id: id, name: "交付", folderID: folder.id, status: .active)
            result.revisionDate = MeetingFixture.start
            result.repeating = false
            return result
        }

        static func catalog(_ projects: [OmniCatalog.Project] = [primary, sibling, nested],
                            tags: [PlanFacet] = [group, draft, review, other], dropped: Set<String> = []) -> OmniCatalog {
            let meta = Dictionary(uniqueKeysWithValues: tags.map {
                ($0.id, OmniCatalog.TagMeta(status: dropped.contains($0.id) ? .dropped : .active, allowsNextAction: true))
            })
            return OmniCatalog(folders: [first, second, child, empty], projects: projects,
                               taskIDs: [], parents: [:], tags: tags, plannedDates: [:], displayOnly: [],
                               completionStates: [:], taskMeta: [:], mutuallyExclusiveTagIDs: [group.id],
                               droppedTagIDs: dropped, capabilities: .init(planned: true), tagMeta: meta)
        }
    }

    @Test("同名客户和同路径项目按标识分开，客户分支只保留工作范围内的子项目")
    func customerAndWorkIntersection() throws {
        let catalog = Sample.catalog()
        let all = try MeetingProjectChoices(catalog: catalog, work: .init(), customerID: nil)
        #expect(all.customerAvailable)
        #expect(Set(all.projects.map(\.id)) == [Sample.primary.id, Sample.sibling.id, Sample.nested.id])
        let work = PlanWorkScope(excludedProjects: [Sample.primary.id])
        let branch = try MeetingProjectChoices(catalog: catalog, work: work, customerID: Sample.first.id)
        #expect(branch.customerAvailable)
        #expect(branch.projects.map(\.id) == [Sample.nested.id])
        #expect(branch.includesProject(Sample.nested.id))
        #expect(!branch.includesProject(Sample.primary.id))
        #expect(!branch.includesProject(Sample.sibling.id))
        #expect(!branch.includesProject(Sample.missing))
        let second = try MeetingProjectChoices(catalog: catalog, work: work, customerID: Sample.second.id)
        let label = try #require(second.projectLabels[Sample.sibling.id])
        #expect(label == all.projectLabels[Sample.sibling.id])
        #expect(label != all.projectLabels[Sample.primary.id])
    }

    @Test("已删除或不在工作范围的客户不回退到全部项目，空目录仍可识别")
    func staleAndEmptyCustomers() throws {
        let catalog = Sample.catalog()
        let work = PlanWorkScope(excludedFolders: [Sample.second.id])
        for id in [Sample.missing, Sample.second.id] {
            let stale = try MeetingProjectChoices(catalog: catalog, work: work, customerID: id)
            #expect(!stale.customerAvailable && stale.projects.isEmpty)
            #expect(!stale.includesProject(Sample.primary.id))
        }
        let empty = try MeetingProjectChoices(catalog: catalog, work: work, customerID: Sample.empty.id)
        #expect(empty.customerAvailable && empty.projects.isEmpty)
        #expect(!empty.includesProject(Sample.primary.id))
    }

    @Test("目录刷新后项目移出客户、状态不明、停止活动、缺少修订或不能排除重复时旧选择失效")
    func refreshedProjectMustRemainEligible() throws {
        let original = Sample.primary
        var unversioned = original, repeating = original, unknown = original
        unversioned.revisionDate = nil
        repeating.repeating = true
        unknown.repeating = nil
        let statuses: [OmniCatalog.ProjectStatus?] = [nil, .onHold, .done, .dropped]
        let inactive = statuses.map { status in
            var project = original
            project.status = status
            return project
        }
        let moved = Sample.project(original.id, in: Sample.second)
        for project in [moved, unversioned, repeating, unknown] + inactive {
            let choices = try MeetingProjectChoices(catalog: Sample.catalog([project, Sample.nested]),
                                                    work: .init(), customerID: Sample.first.id)
            #expect(!choices.includesProject(original.id))
            #expect(choices.projects.map(\.id) == [Sample.nested.id])
        }
    }

    @Test("互斥标签替换同组旧值，失效、已停用或重复的新增标签不挤掉现有选择")
    func tagConflicts() throws {
        let catalog = Sample.catalog()
        let choices = try MeetingProjectChoices(catalog: catalog, work: .init(), customerID: nil)
        let previous = [Sample.other.id, Sample.draft.id]
        let next = previous + [Sample.review.id]
        #expect(choices.tags.contains(Sample.review))
        #expect(choices.selectingTags(next, replacing: previous) == [Sample.other.id, Sample.review.id])
        for blocked in [Sample.missing, Sample.draft.id] {
            #expect(choices.selectingTags(previous + [blocked], replacing: previous) == previous)
        }
        for blocked in [Sample.review.id, Sample.group.id] {
            let refreshed = try MeetingProjectChoices(catalog: Sample.catalog(dropped: [blocked]),
                                                      work: .init(), customerID: nil)
            #expect(refreshed.selectingTags(next, replacing: previous) == previous)
        }
        let stale = try MeetingProjectChoices(catalog: Sample.catalog(dropped: [Sample.draft.id]),
                                              work: .init(), customerID: nil)
        #expect(!stale.acceptsTags(previous))
        #expect(stale.selectingTags(next, replacing: previous) == previous)
        #expect(stale.selectingTags([], replacing: previous).isEmpty)
    }

    @Test("目录失效的旧标签只允许显式移除，移除后不能再次添加")
    func staleTagRemoval() throws {
        let catalog = Sample.catalog(tags: [Sample.group, Sample.review, Sample.other])
        let choices = try MeetingProjectChoices(catalog: catalog, work: .init(), customerID: nil)
        let valid = [Sample.other.id], previous = valid + [Sample.draft.id]
        #expect(!choices.tags.contains(Sample.draft))
        #expect(choices.selectingTags(previous, replacing: previous) == previous)
        let edited = choices.selectingTags(previous + [Sample.review.id], replacing: previous)
        #expect(edited.contains(Sample.draft.id) && edited.contains(Sample.other.id))
        #expect(choices.selectingTags(valid, replacing: previous) == valid)
        #expect(choices.selectingTags(previous, replacing: valid) == valid)
    }

    @Test("非法客户标识被拒绝，目录能力变化后停止新增计划日期")
    func invalidCustomerAndUnsupportedPlanning() throws {
        var catalog = Sample.catalog()
        #expect(throws: Problem.self) {
            try MeetingProjectChoices(catalog: catalog, work: .init(), customerID: String())
        }
        #expect(try MeetingProjectChoices(catalog: catalog, work: .init(), customerID: nil).allowsPlanned)
        catalog.capabilities?.planned = false
        let choices = try MeetingProjectChoices(catalog: catalog, work: .init(), customerID: nil)
        #expect(!choices.allowsPlanned)
        #expect(!choices.includesProject(nil))
        #expect(choices.includesProject(Sample.primary.id))
    }
}
