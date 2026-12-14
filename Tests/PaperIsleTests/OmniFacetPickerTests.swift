import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct OmniFacetPickerTests {
    private enum Sample {
        static let project = "proj-a", otherProject = "proj-b", title = "核对交接"
        static let tag = PlanFacet(id: "tag-a", path: ["远程", "跟进"])
        static let otherTag = PlanFacet(id: "tag-b", path: ["现场", "跟进"])
        static let customer = "customer", empty = "empty", missing = "missing"
        static let due = Date(timeIntervalSince1970: 1_900_000_000)
        static let selection = TaskFacetSelection(projectIDs: [project], tagIDs: [otherTag.id, tag.id])
        static let catalog = OmniCatalog(
            folders: [.init(id: customer, name: "客户", parentID: nil),
                      .init(id: "a", name: "Team A", parentID: customer),
                      .init(id: "b", name: "Team B", parentID: nil),
                      .init(id: empty, name: "未分配", parentID: nil)],
            projects: [.init(id: project, name: "交付", folderID: "a"),
                       .init(id: otherProject, name: "交付", folderID: "b")],
            taskIDs: [], parents: [:], tags: [.init(id: "online", path: ["远程"]), tag,
                                           .init(id: "onsite", path: ["现场"]), otherTag],
            plannedDates: [:], displayOnly: [])
        static let receipt = Data(#"{"id":"mock-task"}"#.utf8)
        static func draft(project: String? = nil, tag: String? = nil, planned: Date? = nil,
                          folder: String? = nil, required: Bool = false, ids: Set<String>? = nil) throws -> OmniEditDraft {
            let target = OmniEditTarget.scheduled(project: project, tag: tag, planned: planned,
                                                  folderID: folder, requireProject: required, projectIDs: ids)
            return try OmniEditDraft(target: target, catalog: catalog, items: [], version: UUID())
        }
    }

    @Test func scopedDraftUsesOnlyMatchingProjectIDsAndPreservesThePlannedMinute() throws {
        let date = Sample.due.addingTimeInterval(0.75)
        var draft = try Sample.draft(project: Sample.project, tag: Sample.tag.id, planned: date, folder: Sample.customer)
        #expect(draft.projects.map(\.id) == [Sample.project])
        #expect(draft.requiresProject && !draft.needsProjectSelection)
        #expect(OmniFacetList.projectLabel(draft.values.projectID, in: draft.projects, required: true)
                == draft.projects.first?.fullName)
        draft.values.title = Sample.title
        let payload = try draft.change().after
        #expect(payload.projectID == Sample.project && payload.tagIDs == [Sample.tag.id])
        #expect(payload.planned == PlanPolicy.calendar.dateInterval(of: .minute, for: date)?.start)
        #expect(payload.parentID == nil && payload.due == nil)
        draft.selectProject(nil)
        #expect(draft.needsProjectSelection)
        #expect(throws: Problem.self) { try draft.change() }
        draft.selectProject(Sample.otherProject)
        #expect(throws: Problem.self) { try draft.change() }
    }

    @Test func unresolvedProjectIsDistinctFromAnExplicitInboxAndCanRemainUnscheduled() throws {
        var inbox = try Sample.draft()
        inbox.values.title = Sample.title
        let payload = try inbox.change().after
        #expect(payload.planned == nil && payload.projectID == nil && payload.tagIDs.isEmpty)
        let required = try Sample.draft(required: true)
        #expect(required.needsProjectSelection)
        #expect(OmniFacetList.projectLabel(nil, in: required.projects, required: true)
                != OmniFacetList.projectLabel(nil, in: inbox.projects, required: false))
        let multiple = try Sample.draft(ids: [Sample.project, Sample.otherProject])
        #expect(multiple.needsProjectSelection && multiple.values.projectID == nil)
    }

    @Test func staleAndInvalidPrefillsCannotWidenTheProjectScope() throws {
        #expect(throws: Problem.self) { try Sample.draft(project: Sample.otherProject, folder: Sample.customer) }
        #expect(throws: Problem.self) { try Sample.draft(project: Sample.missing) }
        #expect(throws: Problem.self) { try Sample.draft(tag: Sample.missing) }
        #expect(throws: Problem.self) { try Sample.draft(folder: Sample.missing) }
        #expect(throws: Problem.self) { try Sample.draft(folder: Sample.empty) }
        #expect(throws: Problem.self) { try Sample.draft(planned: Date(timeIntervalSince1970: .infinity)) }
        #expect(throws: Problem.self) { try Sample.draft(planned: PlanPolicy.latest.addingTimeInterval(1)) }
        #expect(throws: Problem.self) { try Sample.draft(ids: []) }
        #expect(throws: Problem.self) { try Sample.draft(ids: [Sample.project, Sample.missing]) }
        #expect(throws: Problem.self) {
            try Sample.draft(folder: Sample.customer, ids: [Sample.project, Sample.otherProject])
        }
    }

    @Test func emptyProjectsAndUnusedTagsAreSearchableByPath() throws {
        try Sample.catalog.validate(items: [])
        let list = try OmniFacetList(Sample.catalog.projectFacets())
        #expect(try list.matches("交付").count == Sample.catalog.projects.count)
        #expect(try list.matches("  team a ").map(\.id) == [Sample.project])
        #expect(try list.matches("无匹配项").isEmpty)
        let tags = try OmniFacetList(#require(Sample.catalog.tags))
        #expect(try tags.matches("现场").map(\.id) == ["onsite", Sample.otherTag.id])
        #expect(try tags.matches(" ").count == Sample.catalog.tags?.count)
        try Sample.selection.validate(in: Sample.catalog)
        try TaskFacetSelection().validate(in: Sample.catalog)
    }

    @Test func duplicatePathsRemainDistinctAndInvalidFiltersAreRejected() throws {
        let duplicate = PlanFacet(id: Sample.otherTag.id, path: Sample.tag.path)
        let list = try OmniFacetList([Sample.tag, duplicate])
        #expect(Set(list.entries.map(\.label)).count == list.entries.count)
        #expect(try list.matches(Sample.tag.id).map(\.id) == [Sample.tag.id])
        #expect(throws: Problem.self) { try OmniFacetList([Sample.tag, Sample.tag]) }
        #expect(throws: Problem.self) { try OmniFacetList([PlanFacet(id: "bad/id", path: Sample.tag.path)]) }
        #expect(throws: Problem.self) { try list.matches("远\n程") }
        #expect(throws: Problem.self) {
            try list.matches(String(repeating: "a", count: PlannerLayout.filterLimit + 1))
        }
    }

    @Test func rejectsInvalidIdentifiersMixedModesAndStaleChoices() throws {
        let tooMany = (0...TaskLinkPolicy.maxTags).map { "tag-\($0)" }
        let invalid: [TaskFacetSelection] = [
            .init(projectIDs: [Sample.project, Sample.otherProject]), .init(projectIDs: [""]),
            .init(projectIDs: ["missing"]), .init(tagIDs: ["bad/id"]), .init(tagIDs: [Sample.project]),
            .init(tagIDs: [Sample.tag.id, Sample.tag.id]), .init(tagIDs: tooMany)
        ]
        for choice in invalid {
            #expect(throws: Problem.self) { try choice.validate(in: Sample.catalog) }
        }
        var missingTags = Sample.catalog
        missingTags.tags = nil
        #expect(throws: Problem.self) { try Sample.selection.validate(in: missingTags) }
        let manual = TaskSubmission(title: Sample.title, note: Sample.title, project: Sample.project,
                                    tags: [Sample.tag.id], due: nil)
        try manual.validate()
        #expect(manual.selectedIDs == nil)
        var mixed = manual
        mixed.selectedIDs = Sample.selection
        #expect(throws: Problem.self) { try mixed.validate() }
    }

    @MainActor @Test func documentTaskUsesSelectedIDsPreservesBacklinkAndCommitsReceipt() async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let doc = Document(title: Sample.title, body: "正文保留在本机")
        let library = Library(id: UUID(), name: "测试库", revision: UUID(), root: home, documents: [doc])
        var draft = TaskDraft(entry: Entry(library: library, mode: .readOnly, doc: doc), anchor: nil)
        draft.selectedIDs = Sample.selection
        draft.due = Sample.due
        let note = draft.note
        #expect(note.hasSuffix(draft.route.address))
        let bridge = OmniFocusBridge { input in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let change = try decoder.decode(OmniTaskChange.self, from: input)
            #expect(change.id == nil && change.before == nil && change.note == note)
            #expect(change.after == OmniTaskValues(title: Sample.title, projectID: Sample.project, parentID: nil,
                                                   tagIDs: Sample.selection.tagIDs, planned: nil, due: Sample.due,
                                                   completed: false))
            return Sample.receipt
        }
        let store = TaskLinkStore(home: home)
        let transfer = TaskTransfer(store: store, destination: bridge, canAccess: { true })
        try await transfer.submit(draft)
        let link = try #require(store.items.first)
        #expect(link.id == draft.route.id && link.remoteID == "mock-task")
    }

    @Test func explicitInboxSelectionUsesInjectedWriterAndUnselectedDraftUsesLegacyNames() async throws {
        let inbox = TaskSubmission(title: Sample.title, note: Sample.title, project: nil, tags: [],
                                   due: nil, selectedIDs: .init())
        let byID = OmniFocusBridge { input in
            let change = try JSONDecoder().decode(OmniTaskChange.self, from: input)
            #expect(change.after.projectID == nil && change.after.tagIDs.isEmpty)
            return Sample.receipt
        }
        _ = try await byID.create(inbox)
        let manual = TaskSubmission(title: Sample.title, note: Sample.title, project: Sample.project,
                                    tags: [Sample.tag.id], due: nil)
        let byName = OmniFocusBridge { input in
            let object = try #require(JSONSerialization.jsonObject(with: input) as? [String: Any])
            #expect(object["project"] as? String == Sample.project)
            #expect(object["tags"] as? [String] == [Sample.tag.id])
            #expect(object["after"] == nil)
            return Sample.receipt
        }
        _ = try await byName.create(manual)
    }
}
