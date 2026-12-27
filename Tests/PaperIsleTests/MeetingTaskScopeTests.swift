import Foundation
import Testing
@testable import PaperIsle

struct MeetingTaskScopeTests {
    private func directory(parent: String = "a") -> OmniCatalog {
        var project = OmniCatalog.Project(id: "project", name: "实施", folderID: "child", status: .active)
        project.revisionDate = .now
        return OmniCatalog(folders: [.init(id: "a", name: "同名", parentID: nil),
                                     .init(id: "b", name: "同名", parentID: nil),
                                     .init(id: "child", name: "子目录", parentID: parent)],
                           projects: [project, .init(id: "paused", name: "实施", folderID: "b", status: .onHold)],
                           taskIDs: [], parents: [:])
    }

    @Test func identityAndMovement() throws {
        let current = try MeetingTaskScope(catalog: directory(), work: .init(), customerID: "a")
        #expect(!current.allows(nil))
        #expect(current.activeProjectIDs == ["project"])
        #expect(try current.folderPath(for: "project") == ["child", "a"])
        #expect(throws: (any Error).self) { try current.folderPath(for: "paused") }
        let moved = try MeetingTaskScope(catalog: directory(parent: "b"), work: .init(), customerID: "a")
        #expect(moved.projectIDs.isEmpty)
        #expect(!moved.allows("project"))
    }

    @Test func invalidSelectionNeverBroadensScope() throws {
        let rules = PlanWorkScope(includedFolders: ["a"])
        let current = try MeetingTaskScope(catalog: directory(), work: rules)
        #expect(!current.allowsUnassigned && !current.allows("paused"))
        #expect(throws: (any Error).self) { try MeetingTaskScope(catalog: directory(), work: rules, customerID: "b") }
        #expect(throws: (any Error).self) { try MeetingTaskScope(catalog: nil, work: rules) }
        #expect(throws: (any Error).self) { try MeetingTaskScope(catalog: nil, work: .init(), customerID: "a") }
        let local = try MeetingTaskScope(catalog: nil, work: .init())
        #expect(local.allowsUnassigned && !local.allows("project"))
    }
}

extension MeetingTaskScopeTests {
    @MainActor @Test func concurrentReservationStopsLocalCommit() async throws {
        try await CitationFixture.run { model, _, entry in
            let store = model.plans
            let check = store.taskLinks.reviewRevisionCheck()
            let original = store.items
            let peer = PlanStore(home: model.files.home)
            let row = PlanItem(title: "测试行动项", key: entry.id, libraryName: entry.libraryName)
            try peer.taskLinks.reserve(id: UUID(), key: entry.id, anchor: nil, title: row.title)
            #expect(throws: (any Error).self) {
                try store.save(row, replacing: nil, verifyBeforeCommit: check)
            }
            let reopened = PlanStore(home: model.files.home)
            #expect(reopened.items == original)
            #expect(reopened.taskLinks.items == peer.taskLinks.items)
        }
    }
}
