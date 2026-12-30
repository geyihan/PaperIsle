import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("四象限空标签目录与绑定")
struct QuadrantEmptyTagTests {
    private let project = PlanFacet(id: "project", path: ["范围", "项目"])
    private let parent = PlanFacet(id: "priority", path: ["标签组"])
    private let one = PlanFacet(id: "one", path: ["标签组", "重要且紧急"])
    private let two = PlanFacet(id: "two", path: ["标签组", "重要不紧急"])
    private let tag = PlanFacet(id: "work", path: ["工作"])

    private func makeCatalog(tags: [PlanFacet],
                             exclusive: Set<String> = [],
                             dropped: Set<String> = []) -> OmniCatalog {
        OmniCatalog(
            folders: [.init(id: "folder", name: "范围", parentID: nil)],
            projects: [.init(id: project.id, name: project.name, folderID: "folder")],
            taskIDs: [],
            parents: [:],
            tags: tags,
            plannedDates: [:],
            displayOnly: [],
            mutuallyExclusiveTagIDs: exclusive,
            droppedTagIDs: dropped
        )
    }

    private func scopedPreferences(config: PlanQuadrantConfig? = nil) -> PlanPreferences {
        var preferences = PlanPreferences()
        preferences.workRules = .init(includedFolders: ["folder"])
        preferences.quadrantConfig = config
        return preferences
    }

    @Test("启用工作文件夹和客户筛选时保留无任务组与部分已绑定组的空标签")
    func emptyAndPartiallyBoundGroupsRemainSelectable() throws {
        let three = PlanFacet(id: "three", path: ["标签组", PlanQuadrant.q3.title])
        let four = PlanFacet(id: "four", path: ["标签组", PlanQuadrant.q4.title])
        let emptyParent = PlanFacet(id: "empty-group", path: ["空标签组"])
        let emptyOne = PlanFacet(id: "empty-one", path: ["空标签组", "重要且紧急"])
        let emptyTwo = PlanFacet(id: "empty-two", path: ["空标签组", "重要不紧急"])
        let catalog = makeCatalog(
            tags: [parent, one, two, three, four, emptyParent, emptyOne, emptyTwo, tag],
            exclusive: [parent.id, emptyParent.id]
        )
        let partial = PlanQuadrantConfig(parentTagID: parent.id, tagIDs: [.q1: one.id, .q2: two.id])
        let preferences = scopedPreferences(config: partial)
        let filter = PlanFilter(customer: .init(folderID: "folder"))
        let directory = try PlanQuadrantDirectory(items: [], preferences: preferences, catalog: catalog, filter: filter)

        #expect(directory.groups.map(\.id) == [parent.id, emptyParent.id])
        for facet in [parent, one, two, three, four, emptyParent, emptyOne, emptyTwo, tag] {
            #expect(directory.choices.contains(facet))
            #expect(directory.byID[facet.id] == facet)
            #expect(directory.issue(facet.id) == nil)
        }

        let emptyConfig = directory.group(emptyParent.id)
        #expect(emptyConfig.parentTagID == emptyParent.id)
        #expect(emptyConfig.tagIDs == [.q1: emptyOne.id, .q2: emptyTwo.id])
        let boundEmpty = try directory.binding(emptyConfig, to: preferences)
        #expect(boundEmpty.quadrantConfig == emptyConfig)
        #expect(boundEmpty.quadrantLocalTags == nil)

        let fullConfig = directory.group(parent.id)
        #expect(fullConfig.parentTagID == parent.id)
        #expect(fullConfig.tagIDs[.q1] == one.id)
        #expect(fullConfig.tagIDs[.q2] == two.id)
        #expect(fullConfig.tagIDs[.q3] == three.id)
        #expect(fullConfig.tagIDs[.q4] == four.id)
        let boundFull = try directory.binding(fullConfig, to: preferences)
        #expect(boundFull.quadrantConfig == fullConfig)
        #expect(boundFull.quadrantLocalTags == nil)

        #expect(throws: (any Error).self) {
            _ = try directory.binding(PlanQuadrantConfig(parentTagID: tag.id, tagIDs: [.q1: one.id]), to: preferences)
        }

        // Ordinary scoped tag directory still filters out tags with no in-scope tasks.
        let work = try preferences.workScope.resolve(catalog: catalog)
        let customer = try filter.customerResolution(in: catalog, work: work)
        let scoped = try PlanTagTree.directory(for: [], catalog: catalog, customer: customer, work: work)
        #expect(scoped.isEmpty)
    }

    @Test("无 catalog 时远端绑定失效且本地标签仍可用")
    func missingCatalogInvalidatesRemoteBindings() throws {
        let customLocal = try PlanFacet.local("自定义")
        let config = PlanQuadrantConfig(parentTagID: parent.id, tagIDs: [.q1: one.id, .q2: two.id, .q3: customLocal.id])
        var preferences = PlanPreferences()
        preferences.quadrantConfig = config
        preferences.quadrantLocalTags = [customLocal]
        let directory = try PlanQuadrantDirectory(items: [], preferences: preferences, catalog: nil, filter: PlanFilter())

        #expect(directory.remote.isEmpty)
        #expect(directory.groups.isEmpty)
        #expect(directory.choices == [customLocal])
        #expect(directory.issue(customLocal.id) == nil)
        #expect(directory.issue(parent.id) != nil)
        #expect(directory.issue(one.id) != nil)
        #expect(throws: (any Error).self) {
            _ = try directory.binding(config, to: preferences)
        }

        let boundLocal = try directory.binding(directory.defaults, to: preferences)
        #expect(boundLocal.quadrantConfig == directory.defaults)
        #expect(boundLocal.quadrantLocalTags?.count == PlanQuadrant.allCases.count)

        let cleared = try directory.binding(nil, to: preferences)
        #expect(cleared.quadrantConfig == nil)
        #expect(cleared.quadrantLocalTags == nil)
    }

    @Test("停用祖先与无可用子项的父标签不能作为可选标签或父组")
    func droppedAncestorAndChildlessGroupRejected() throws {
        let droppedParent = PlanFacet(id: "dropped-parent", path: ["停用组"])
        let droppedDescendant = PlanFacet(id: "dropped-child", path: ["停用组", "重要且紧急"])
        let emptyAfterDrop = PlanFacet(id: "empty-after-drop", path: ["仅剩停用子项"])
        let leafDropped = PlanFacet(id: "leaf-dropped", path: ["仅剩停用子项", "重要不紧急"])
        let catalog = makeCatalog(
            tags: [droppedParent, droppedDescendant, emptyAfterDrop, leafDropped, tag],
            dropped: [droppedParent.id, leafDropped.id]
        )
        let preferences = scopedPreferences()
        let filter = PlanFilter(customer: .init(folderID: "folder"))
        let directory = try PlanQuadrantDirectory(items: [], preferences: preferences, catalog: catalog, filter: filter)

        #expect(directory.groups.isEmpty)
        #expect(directory.choices == [emptyAfterDrop, tag])
        #expect(directory.byID[droppedParent.id] == droppedParent)
        #expect(directory.byID[droppedDescendant.id] == droppedDescendant)
        #expect(directory.issue(droppedParent.id) != nil)
        #expect(directory.issue(droppedDescendant.id) != nil)
        #expect(directory.issue(leafDropped.id) != nil)
        #expect(directory.issue(emptyAfterDrop.id) == nil)
        #expect(directory.issue(tag.id) == nil)

        #expect(throws: (any Error).self) {
            _ = try directory.checked(droppedDescendant.id)
        }
        #expect(throws: (any Error).self) {
            _ = try directory.binding(
                PlanQuadrantConfig(parentTagID: droppedParent.id, tagIDs: [.q1: droppedDescendant.id]),
                to: preferences
            )
        }
        #expect(throws: (any Error).self) {
            _ = try directory.binding(
                PlanQuadrantConfig(parentTagID: emptyAfterDrop.id, tagIDs: [.q1: tag.id]),
                to: preferences
            )
        }
    }

    @Test("规则重要性标签必须来自当前目录")
    func classificationTagsMustBeCurrentDirectoryEntries() throws {
        let catalog = makeCatalog(tags: [parent, one, two, tag])
        let preferences = scopedPreferences()
        let directory = try PlanQuadrantDirectory(items: [], preferences: preferences, catalog: catalog,
                                                   filter: PlanFilter(customer: .init(folderID: "folder")))
        let config = PlanQuadrantConfig(
            tagIDs: [.q1: one.id],
            classification: .init(mode: .deadline, importantTagIDs: ["deleted-tag"], urgentWithinDays: 2))

        #expect(throws: (any Error).self) {
            _ = try directory.binding(config, to: preferences)
        }
    }

    @Test("非法目录结构会被拒绝")
    func invalidCatalogStructuresThrow() throws {
        let invalidCatalogs = [
            makeCatalog(tags: [PlanFacet(id: "orphan", path: ["不存在", "子项"])]),
            makeCatalog(tags: [PlanFacet(id: "empty-path", path: [])]),
            makeCatalog(tags: [PlanFacet(id: "dup-1", path: ["重复"]), PlanFacet(id: "dup-2", path: ["重复"])]),
            makeCatalog(tags: (0...OmniCatalog.maxTags).map { PlanFacet(id: "t\($0)", path: ["标签\($0)"]) }),
            makeCatalog(tags: [tag], dropped: ["missing"]),
            makeCatalog(tags: [tag], exclusive: ["missing"])
        ]
        for catalog in invalidCatalogs {
            #expect(throws: (any Error).self) {
                _ = try PlanQuadrantDirectory(items: [], preferences: PlanPreferences(), catalog: catalog, filter: PlanFilter())
            }
        }
    }
}
