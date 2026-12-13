import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct OmniCatalogStoreTests {
    private typealias Config = PlanArchivePolicy
    private typealias Object = [String: Any]
    private enum Sample {
        static let root = "folder1", emptyFolder = "folder2", project = "project1", emptyProject = "project2"
        static let other = "project3", title = "交付项目", folder = "客户", empty = "待启动"
        static let parent = "parent", child = "child"
        static let group = PlanFacet(id: "tagGroup", path: ["工作"])
        static let tag = PlanFacet(id: "tag", path: group.path + ["跟进"])
        static let unusedTag = PlanFacet(id: "unused", path: group.path + ["待确认"])
        static let planned = DateComponents(hour: 13, minute: 45, second: 16)
        static let changed = DateComponents(hour: 14, minute: 30, second: 49)
        static let monday = DateComponents(year: 2026, month: 12, day: 7)
        static let schema = "schema", documents = "projectDocuments", weeks = "weeks"
        static let catalog = "catalog", lastSync = "lastSync"
    }

    private let key = EntryKey(library: UUID(), document: UUID())

    private func isolated(_ run: (PlanStore, URL, URL) throws -> Void) throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        try run(PlanStore(home: home), home, home.appending(path: Config.file))
    }

    private func archive(_ file: URL) throws -> Object {
        let bytes = try Data(contentsOf: file)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? Object)
    }

    private func sample(id: String = Sample.project, name: String = Sample.title, moved: Bool = false) -> OmniSnapshot {
        let project = PlanFacet(id: id, path: moved ? [name] : [Sample.folder, name])
        let records = [Sample.parent, Sample.child].map {
            OmniPlanRecord(id: $0, title: $0, project: project, tags: [], planned: nil, due: nil,
                           completed: nil, status: .open)
        }
        let catalog = OmniCatalog(
            folders: [.init(id: Sample.root, name: Sample.folder, parentID: nil),
                      .init(id: Sample.emptyFolder, name: Sample.empty, parentID: Sample.root)],
            projects: [.init(id: id, name: name, folderID: moved ? nil : Sample.root),
                       .init(id: Sample.emptyProject, name: Sample.empty, folderID: nil)],
            taskIDs: records.map(\.id), parents: [Sample.child: Sample.parent])
        return OmniSnapshot(items: records, catalog: catalog)
    }

    @Test func legacyAndWeeklyArchivesUpgradeOnlyOnCompleteSnapshot() throws {
        try isolated { store, home, file in
            let start = try #require(PlanPolicy.calendar.date(from: Sample.monday))
            let first = sample()
            try store.merge(first.items, links: [])
            #expect(try archive(file)[Sample.schema] as? Int == Config.legacy)
            let ids = store.items.map(\.id)
            try store.saveWeek(start: start, notes: WeekNotes(summary: Sample.title), version: store.generation)
            #expect(try archive(file)[Sample.schema] as? Int == Config.weekly)
            let previous = PlanStore(home: home)
            #expect(previous.catalog == nil && previous.projectDocuments.isEmpty)
            try previous.mergeSnapshot(first, links: [])
            #expect(try archive(file)[Sample.schema] as? Int == Config.schema)
            let reopened = PlanStore(home: home)
            #expect(reopened.catalog == first.catalog && reopened.issue == nil)
            #expect(reopened.items.map(\.id) == ids && reopened.weeks == store.weeks)
            try reopened.deleteWeek(start: start, version: reopened.generation)
            #expect(try archive(file)[Sample.schema] as? Int == Config.schema)
            #expect(PlanStore(home: home).catalog == first.catalog)
        }
    }

    @Test func bindingsSurviveRenameMoveAbsenceAndLocalChangesWithoutMatchingByName() throws {
        try isolated { store, home, _ in
            try store.mergeSnapshot(sample(), links: [])
            let original = try #require(store.items.first)
            try store.setProjectDocument(key, projectID: Sample.project, linked: true, version: store.generation)
            let rev = store.generation
            try store.setProjectDocument(key, projectID: Sample.project, linked: true, version: rev)
            #expect(store.generation == rev)
            let local = PlanItem(title: Sample.title)
            try store.save(local, replacing: nil)
            try store.configure(PlanPreferences(group: .project))
            try store.remove(local)
            let moved = sample(name: Sample.empty, moved: true)
            try store.mergeSnapshot(moved, links: [])
            let edited = try #require(store.items.first)
            #expect(edited.id == original.id && edited.project?.path == [Sample.empty])
            try store.mergeSnapshot(sample(id: Sample.other), links: [])
            let reopened = PlanStore(home: home)
            #expect(reopened.projectDocuments == [Sample.project: [key]])
            #expect(reopened.projectDocuments[Sample.other] == nil)
            #expect(throws: Problem.self) {
                try reopened.setProjectDocument(key, projectID: Sample.project, linked: true, version: reopened.generation)
            }
            try reopened.mergeSnapshot(moved, links: [])
            #expect(reopened.projectDocuments[Sample.project] == [key])
            try reopened.setProjectDocument(key, projectID: Sample.project, linked: false, version: reopened.generation)
            #expect(PlanStore(home: home).projectDocuments.isEmpty)
        }
    }

    @Test func catalogOnlyChangesReachTheCalendarAfterReloadWithoutReschedulingChildren() throws {
        try isolated { store, home, _ in
            let calendar = PlanPolicy.calendar
            let start = try #require(calendar.date(from: Sample.monday))
            let original = try #require(calendar.date(byAdding: Sample.planned, to: start))
            let changed = try #require(calendar.date(byAdding: Sample.changed, to: start))
            let source = sample()
            @MainActor func refresh(_ instant: Date, tags: [PlanFacet]) throws {
                var catalog = source.catalog
                catalog.tags = tags
                catalog.plannedDates = [Sample.parent: instant]
                catalog.displayOnly = []
                let records = source.items.map { row in
                    OmniPlanRecord(id: row.id, title: row.title, project: row.project, tags: [],
                                   planned: row.id == Sample.parent ? instant : nil, due: nil,
                                   completed: nil, status: .open)
                }
                try store.mergeSnapshot(.init(items: records, catalog: catalog), links: [])
            }
            try refresh(original, tags: [])
            let prior = store.items
            try refresh(changed, tags: [Sample.group, Sample.unusedTag])
            let reopened = PlanStore(home: home)
            #expect(reopened.items == prior)
            let page = try PlanProjection.make(items: reopened.items, preferences: .init(), filter: .init(focus: start),
                                               catalog: reopened.catalog)
            let tag = try #require(page.chooserBuckets.first { $0.id == Sample.unusedTag.id })
            #expect(tag.count == 0 && tag.path == Sample.unusedTag.fullName)
            let child = try #require(page.days.first?.outline.rows.first { $0.item.remoteID == Sample.child })
            #expect(child.isContext && child.schedule?.time == changed && child.schedule?.inherited == true)
            #expect(child.item.planned == nil && child.item.remotePlan == nil && child.item.moves.isEmpty)
            #expect(page.stats.total == 1 && page.stats.postponed == 0)
        }
    }

    @Test func fullCatalogPreservesExactTimesUnusedTagsAndProtectedTitlesAcrossReloads() throws {
        try isolated { store, home, file in
            let calendar = PlanPolicy.calendar
            let start = try #require(calendar.date(from: Sample.monday))
            let time = try #require(calendar.date(byAdding: Sample.planned, to: start))
            let changed = try #require(calendar.date(byAdding: Sample.changed, to: start))
            let first = sample()
            try store.mergeSnapshot(first, links: [])
            let legacy = PlanStore(home: home)
            #expect(legacy.catalog == first.catalog)
            #expect(legacy.catalog?.tags == nil && legacy.catalog?.plannedDates == nil)
            #expect(legacy.catalog?.displayOnly == nil)

            func records(_ date: Date) -> [OmniPlanRecord] {
                first.items.map { row in
                    OmniPlanRecord(id: row.id, title: row.title, project: row.project, tags: [Sample.tag],
                                   planned: row.id == Sample.child ? date : nil, due: nil, completed: nil, status: .open)
                }
            }
            var complete = first.catalog
            complete.tags = [Sample.group, Sample.tag, Sample.unusedTag]
            complete.plannedDates = [Sample.child: time]
            complete.displayOnly = [Sample.parent]
            try legacy.mergeSnapshot(.init(items: records(time), catalog: complete), links: [])
            let reopened = PlanStore(home: home)
            #expect(reopened.catalog == complete && reopened.issue == nil)
            #expect(reopened.items.first { $0.remoteID == Sample.child }?.remotePlan == start)
            let bytes = try Data(contentsOf: file)
            var invalid = complete
            invalid.tags = [Sample.group, Sample.unusedTag]
            #expect(throws: Problem.self) { try reopened.mergeSnapshot(.init(items: records(time), catalog: invalid), links: []) }
            invalid = complete
            invalid.plannedDates = nil
            #expect(throws: Problem.self) { try reopened.mergeSnapshot(.init(items: records(time), catalog: invalid), links: []) }
            invalid = complete
            invalid.displayOnly = nil
            #expect(throws: Problem.self) { try reopened.mergeSnapshot(.init(items: records(time), catalog: invalid), links: []) }
            invalid.displayOnly = [Sample.other]
            #expect(throws: Problem.self) { try reopened.mergeSnapshot(.init(items: records(time), catalog: invalid), links: []) }
            #expect(throws: Problem.self) { try reopened.mergeSnapshot(.init(items: records(changed), catalog: complete), links: []) }
            #expect(try Data(contentsOf: file) == bytes)

            complete.plannedDates = [Sample.child: changed]
            try reopened.mergeSnapshot(.init(items: records(changed), catalog: complete), links: [])
            let fresh = PlanStore(home: home)
            #expect(fresh.catalog == complete && fresh.issue == nil)
            let child = try #require(fresh.items.first { $0.remoteID == Sample.child })
            #expect(child.remotePlan == start && child.planned == start && child.moves.isEmpty)
        }
    }

    @Test func remoteRescheduleBeyondManualLimitPreservesHistoryAndCommitsOtherChanges() throws {
        try isolated { store, home, file in
            let start = try #require(PlanPolicy.calendar.date(from: Sample.monday))
            let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
            func snapshot(_ day: Date?, title: String = Sample.child) -> OmniSnapshot {
                let parent = OmniPlanRecord(id: Sample.parent, title: Sample.parent, project: nil, tags: [],
                                            planned: day, due: nil, completed: nil, status: .open)
                let other = OmniPlanRecord(id: Sample.child, title: title, project: nil, tags: [],
                                           planned: nil, due: nil, completed: nil, status: .open)
                var dates = [String: Date]()
                dates[parent.id] = day
                let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [parent.id, other.id], parents: [:],
                                          tags: [], plannedDates: dates, displayOnly: [])
                return OmniSnapshot(items: [parent, other], catalog: catalog)
            }
            try store.mergeSnapshot(snapshot(start), links: [])
            var current = start
            for _ in 0..<PlanPolicy.maxMoves {
                current = current == start ? next : start
                try store.mergeSnapshot(snapshot(current), links: [])
            }
            let before = try #require(store.items.first { $0.remoteID == Sample.parent })
            #expect(before.moves.count == PlanPolicy.maxMoves)
            var manual = before
            manual.planned = nil
            #expect(throws: Problem.self) { try store.save(manual, replacing: before, reason: Sample.title) }
            let updated = snapshot(nil, title: Sample.title)
            try store.mergeSnapshot(updated, links: [])
            try store.mergeSnapshot(updated, links: [])
            try store.mergeSnapshot(snapshot(start, title: Sample.title), links: [])
            let live = try WeekSnapshot.capture(items: store.items, start: start, at: start)
            try store.saveWeek(start: start, notes: .init(), version: store.generation)
            let disk = PlanStore(home: home)
            let moved = try #require(disk.items.first { $0.id == before.id })
            #expect(moved.moves.starts(with: before.moves) && moved.moves.count == PlanPolicy.maxMoves + 2)
            #expect(moved.moves.last?.from == nil && moved.moves.last?.to == start)
            #expect(moved.original == start && moved.planned == start && moved.remotePlan == start)
            #expect(disk.items.first { $0.remoteID == Sample.child }?.title == Sample.title)
            let history = try WeekHistory.make(start: start, snapshots: disk.weeks, live: live)
            #expect(history.movements.first?.count == PlanPolicy.maxMoves + 1)
            #expect(PlanStats(disk.items).postponed == PlanPolicy.maxMoves + 1)
            // A malformed subsequent batch must still leave the entire last good archive alone.
            let baseline = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try disk.mergeSnapshot(snapshot(next, title: ""), links: []) }
            #expect(try Data(contentsOf: file) == baseline)
        }
    }

    @Test func invalidPartialSnapshotAndStaleLinkCannotChangeTheLastGoodRevision() throws {
        try isolated { store, home, file in
            let initial = sample()
            try store.mergeSnapshot(initial, links: [])
            let other = PlanStore(home: home)
            let before = store.generation
            try store.setProjectDocument(key, projectID: Sample.emptyProject, linked: true, version: before)
            let bytes = try Data(contentsOf: file)
            let version = store.generation
            let bad = OmniSnapshot(items: sample(name: Sample.empty).items, catalog: initial.catalog)
            #expect(throws: Problem.self) { try store.mergeSnapshot(bad, links: []) }
            #expect(throws: Problem.self) { try store.merge(initial.items, links: []) }
            #expect(throws: Problem.self) {
                try store.setProjectDocument(key, projectID: Sample.emptyProject, linked: false, version: before)
            }
            #expect(throws: Problem.self) {
                try other.setProjectDocument(key, projectID: Sample.project, linked: true, version: other.generation)
            }
            for id in ["", "../", Sample.other, Sample.root] {
                #expect(throws: Problem.self) {
                    try store.setProjectDocument(key, projectID: id, linked: true, version: version)
                }
            }
            #expect(store.generation == version && store.catalog == initial.catalog)
            #expect(store.projectDocuments == [Sample.emptyProject: [key]])
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func incompleteOrDowngradedArchivesFailClosedAndKeepLastGoodData() throws {
        try isolated { store, _, file in
            let initial = sample()
            try store.mergeSnapshot(initial, links: [])
            try store.setProjectDocument(key, projectID: Sample.project, linked: true, version: store.generation)
            let clean = try archive(file)
            var mutations = [Object]()
            for field in [Sample.catalog, Sample.weeks, Sample.lastSync, Sample.documents] {
                var changed = clean
                changed.removeValue(forKey: field)
                mutations.append(changed)
            }
            var downgraded = clean
            downgraded[Sample.schema] = Config.legacy
            downgraded.removeValue(forKey: Sample.weeks)
            mutations.append(downgraded)
            for map in [[Sample.project: [key, key]], [Sample.project: []], ["": [key]]] {
                var changed = clean
                changed[Sample.documents] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(map))
                mutations.append(changed)
            }
            for bad in mutations {
                let bytes = try JSONSerialization.data(withJSONObject: bad)
                try bytes.write(to: file)
                store.reload()
                #expect(store.issue != nil && store.catalog == initial.catalog)
                #expect(store.projectDocuments == [Sample.project: [key]])
                #expect(throws: Problem.self) { try store.clearRemote() }
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
    }

    @Test func clearRemovesCatalogBindingsAndUnavailableTasksButKeepsLocalPlans() throws {
        try isolated { store, home, file in
            let local = PlanItem(title: Sample.title)
            try store.save(local, replacing: nil)
            try store.mergeSnapshot(sample(), links: [])
            try store.setProjectDocument(key, projectID: Sample.emptyProject, linked: true, version: store.generation)
            let empty = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:])
            try store.mergeSnapshot(OmniSnapshot(items: [], catalog: empty), links: [])
            #expect(store.items.contains(where: { $0.missing }))
            #expect(store.projectDocuments[Sample.emptyProject] == [key])
            try store.clearRemote()
            let reopened = PlanStore(home: home)
            #expect(reopened.items == [local] && reopened.issue == nil && reopened.lastSync == nil)
            #expect(reopened.catalog == nil && reopened.projectDocuments.isEmpty)
            let data = try archive(file)
            #expect(data[Sample.documents] == nil && data[Sample.catalog] == nil)
            #expect(data[Sample.schema] as? Int == Config.legacy)
        }
    }
}
