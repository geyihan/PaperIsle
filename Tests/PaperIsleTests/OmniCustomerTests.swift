import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("客户目录、常用筛选与本机计划兼容性")
@MainActor
struct OmniCustomerTests {
    private enum Sample {
        static let root = OmniCatalog.Folder(id: "root_A", name: "书展", parentID: nil)
        static let other = OmniCatalog.Folder(id: "root_B", name: root.name, parentID: nil)
        static let child = OmniCatalog.Folder(id: "branch", name: "展区", parentID: root.id)
        static let project = OmniCatalog.Project(id: root.id, name: "布展", folderID: child.id)
        static let tag = PlanFacet(id: "focus", path: ["关注"])
        static let scope = OmniCustomerScope(folderID: root.id, projectID: project.id, tagID: tag.id)
        static let name = "书展 Plan"
        static func catalog(_ folders: [OmniCatalog.Folder] = [root, child, other]) -> OmniCatalog {
            .init(folders: folders, projects: [project], taskIDs: [], parents: [:],
                  tags: [tag], plannedDates: [:], displayOnly: [], completionStates: [:])
        }
        static func saved(_ name: String = Sample.name) -> OmniSavedCustomer {
            .init(id: UUID(), name: name, scope: scope)
        }
    }
    private typealias S = Sample

    private func isolated(_ body: (PlanStore, URL) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(.init(items: [], catalog: S.catalog()), links: [])
        try body(store, home)
    }

    @Test func sameNameAndSeparateNamespacesSurviveReorder() throws {
        let index = try OmniFolderIndex(catalog: S.catalog())
        let reversed = S.catalog([S.other, S.child, S.root])
        let otherIndex = try OmniFolderIndex(catalog: reversed)
        let label = try #require(index.label(for: S.root.id))
        #expect(!label.contains(S.root.id))
        #expect(label != index.label(for: S.other.id))
        #expect(label == otherIndex.label(for: S.root.id))
        let choices = try OmniFacetList(index.folders, labels: index.folderNames)
        #expect(try choices.matches(label).map(\.id) == [S.root.id])
        #expect(try index.projectIDs(in: S.root.id) == [S.project.id])
        #expect(try index.projectIDs(in: S.other.id) == [])
        #expect(try index.projectIDs(in: "deleted") == nil)
        #expect(try S.catalog().contains(S.scope))
        #expect(try !S.catalog().contains(.init(folderID: S.other.id, projectID: S.project.id)))
    }

    @Test func invalidPathsAndUntrustedIdentifiersAreRejected() throws {
        let orphan = OmniCatalog.Folder(id: "orphan", name: S.root.name, parentID: "missing")
        let cycle = OmniCatalog.Folder(id: "cycle", name: S.root.name, parentID: "cycle")
        let deep = (0...PlanPolicy.maxDepth).map { n in
            OmniCatalog.Folder(id: "f\(n)", name: S.root.name, parentID: n == 0 ? nil : "f\(n - 1)")
        }
        for invalid in [[orphan], [cycle], [S.root], deep] {
            let catalog = S.catalog(S.catalog().folders + invalid)
            #expect(throws: (any Error).self) { try OmniFolderIndex(catalog: catalog) }
        }
        for invalid in ["", "a/b", "a\nb", String(repeating: "a", count: 1024)] {
            #expect(throws: (any Error).self) { try OmniCustomerScope(folderID: invalid).validate() }
            #expect(throws: (any Error).self) { try OmniCustomerScope(folderID: S.root.id, tagID: invalid).validate() }
            #expect(throws: (any Error).self) { try OmniCustomerScope(folderID: S.root.id, projectID: invalid).validate() }
        }
    }

    @Test func applyingAndClearingKeepDateAndResetOldFacetSelection() {
        var filter = PlanFilter(scope: .month, selected: [S.other.id])
        let day = filter.focus
        filter.setCustomer(S.scope)
        #expect(filter.customer == S.scope && filter.selected.isEmpty && filter.source == .omniFocus)
        let today = OmniTodayIndex.Filter(customer: filter.customer)
        #expect(today.folderID == S.root.id && today.project == .project(S.project.id) && today.tag == .tag(S.tag.id))
        filter.setCustomer(nil)
        #expect(filter.customer == nil && filter.source == nil && filter.focus == day && filter.scope == .month)
        #expect(OmniTodayIndex.Filter(customer: nil) == .init())
    }

    @Test("旧筛选只读外部任务，保存的混合筛选重启后恢复，损坏的来源值拒绝载入")
    func sourceCompatibility() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var fields = try #require(JSONSerialization.jsonObject(with: encoder.encode(S.scope)) as? [String: Any])
        fields.removeValue(forKey: "sources")
        let legacy = try decoder.decode(OmniCustomerScope.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(legacy == S.scope && legacy.sources == .omni)
        for invalid: Any in ["", "future", false, NSNull()] {
            fields["sources"] = invalid
            let data = try JSONSerialization.data(withJSONObject: fields)
            #expect(throws: DecodingError.self) { try decoder.decode(OmniCustomerScope.self, from: data) }
        }
        try isolated { store, home in
            var scope = legacy
            scope.sources = .all
            try store.saveCustomer(name: S.name, scope: scope, version: store.generation)
            let saved = try #require(PlanStore(home: home).preferences.savedCustomers?.first)
            #expect(saved.scope == scope)
            var filter = PlanFilter()
            filter.setCustomer(saved.scope)
            #expect(filter.source == nil && filter.customer == scope)
            #expect(OmniTodayIndex.Filter(customer: filter.customer).sources == .all)
            filter.setCustomer(nil)
            #expect(OmniTodayIndex.Filter(customer: filter.customer).sources == .omni)
        }
    }

    @Test func presetsReopenAndFollowLiveDirectoryWithoutSilentFallback() throws {
        try isolated { store, home in
            #expect(PlanStore(home: home).preferences.savedCustomers == nil)
            try store.saveCustomer(name: " \(S.name) ", scope: S.scope, version: store.generation)
            let reopened = PlanStore(home: home)
            let entry = try #require(reopened.preferences.savedCustomers?.first)
            #expect(entry.name == S.name && entry.scope == S.scope)
            let movedChild = OmniCatalog.Folder(id: S.child.id, name: "新展区", parentID: S.other.id)
            let changed = S.catalog([S.root, S.other, movedChild])
            try reopened.mergeSnapshot(.init(items: [], catalog: changed), links: [])
            let moved = PlanStore(home: home)
            #expect(moved.issue == nil && moved.preferences.savedCustomers == [entry])
            let index = try OmniFolderIndex(catalog: #require(moved.catalog))
            #expect(try index.resolve(entry.scope) == nil)
            #expect(try index.projectIDs(in: S.other.id) == [S.project.id])
            #expect(throws: (any Error).self) {
                try moved.saveCustomer(name: S.tag.fullName, scope: entry.scope, version: moved.generation)
            }
            try moved.removeCustomer(entry.id, version: moved.generation)
            #expect(PlanStore(home: home).preferences.savedCustomers == nil)
        }
    }

    @Test func staleWritersAndInvalidNamesCannotOverwriteFilters() throws {
        try isolated { store, home in
            let stale = PlanStore(home: home)
            let before = store.generation
            try store.saveCustomer(name: S.name, scope: S.scope, version: before)
            let version = store.generation
            let entry = try #require(store.preferences.savedCustomers?.first)
            for name in [" ", S.name.lowercased(), "a\nb", String(repeating: "字", count: OmniSavedCustomer.nameLimit + 1)] {
                #expect(throws: (any Error).self) { try store.saveCustomer(name: name, scope: S.scope, version: version) }
            }
            #expect(throws: (any Error).self) { try store.removeCustomer(entry.id, version: before) }
            #expect(throws: (any Error).self) {
                try stale.saveCustomer(name: S.root.name, scope: S.scope, version: stale.generation)
            }
            #expect(store.generation == version && PlanStore(home: home).preferences.savedCustomers == [entry])
            try store.clearRemote()
            let cleared = PlanStore(home: home)
            #expect(cleared.preferences.savedCustomers == nil && cleared.catalog == nil)
        }
    }

    @Test func invalidArchiveEntriesCannotDuplicateOrExceedLimits() throws {
        let entry = S.saved()
        let duplicate = OmniSavedCustomer(id: entry.id, name: S.tag.fullName, scope: entry.scope)
        #expect(throws: (any Error).self) { try OmniSavedCustomer.validate([entry, duplicate]) }
        let full = (0..<OmniSavedCustomer.limit).map { S.saved("展区\($0)") }
        try OmniSavedCustomer.validate(full)
        #expect(throws: (any Error).self) { try OmniSavedCustomer.validate(full + [entry]) }
    }
}
