import Foundation
import IsleCore
import JavaScriptCore
import Testing
@testable import PaperIsle

@MainActor @Suite("会议行动项创建到指定项目")
struct MeetingProjectDestinationTests {
    private typealias Options = MeetingProjectOptions

    private enum Sample {
        static let root = OmniCatalog.Folder(id: "root", name: "示例分区", parentID: nil)
        static let other = OmniCatalog.Folder(id: "other", name: root.name, parentID: nil)
        static let branch = OmniCatalog.Folder(id: "branch", name: "筹备", parentID: root.id)
        static let project = PlanFacet(id: "selected", path: [root.name, branch.name, "校对"])
        static let outside = "outside", missing = "missing", malformed = "bad/id"
        static let group = PlanFacet(id: "group", path: ["阶段"])
        static let tag = PlanFacet(id: "first", path: group.path + ["初审"])
        static let sibling = PlanFacet(id: "second", path: group.path + ["复核"])
        static let dropped = PlanFacet(id: "old", path: ["停用"])
        static let child = PlanFacet(id: "old-child", path: dropped.path + ["已归档"])
        static let tags = [group, tag, sibling, dropped, child]
        static let title = "整理样张", privateText = "仅保留在纪要中的示例内容"
        static let body = [privateText, MeetingNotePolicy.actions, "- [ ] " + title].joined(separator: "\n")
        static let planned = MeetingFixture.start
        static let modified = planned.addingTimeInterval(-GanttSlotPlan.secondsPerMinute)
        static let due = planned.addingTimeInterval(TimeInterval(PlanClock.minutesPerDay) * GanttSlotPlan.secondsPerMinute)
        static let estimate = PlanCapacitySettings.defaultBlock
        static let payloadKeys: Set<String> = ["after", "execution"]
        static let longTitle = String(repeating: "文", count: MeetingActionPolicy.titleLimit + OmniWritePolicy.one)
        static let probe = """
        (function (expected) {
            const parentFolder = expected.folders.reduceRight(
                (parent, id) => ({id: {primaryKey: id}, parent}), null)
            const project = {id: {primaryKey: expected.id}, name: expected.name,
                             status: Project.Status.Active, repetitionRule: null, parentFolder}
            const modified = new Date(Math.round(expected.modified))
            const changed = new Date(modified.getTime() + \(OmniWritePolicy.one))
            const previous = {...expected}
            delete previous.modified
            return {
                same: executionProject({...project, modified}, expected),
                changed: executionProject({...project, modified: changed}, expected),
                missing: executionProject(project, expected),
                fallback: executionProject({...project, task: {modified}}, expected),
                conflicting: executionProject({...project, modified: changed, task: {modified}}, expected),
                legacy: executionProject(project, previous)
            }
        })
        """
        static let host = "const Project = {Status: {Active: 'active'}}"
        static let expectedChecks = ["same": true, "changed": false, "missing": false,
                                     "fallback": true, "conflicting": false, "legacy": true]

        static func row(_ id: String, folder: String = branch.id, status: OmniCatalog.ProjectStatus? = .active,
                        repeating: Bool? = false, revision: Date? = modified) -> OmniCatalog.Project {
            var row = OmniCatalog.Project(id: id, name: project.name, folderID: folder, status: status)
            row.repeating = repeating
            row.revisionDate = revision
            return row
        }

        static let blocked = [row("paused", status: .onHold), row("done", status: .done),
                              row("dropped", status: .dropped), row("unknown", status: nil),
                              row("series", repeating: true), row("legacy", repeating: nil),
                              row("unversioned", revision: nil)]

        static func catalog(parent: String = root.id) -> OmniCatalog {
            let nested = OmniCatalog.Folder(id: branch.id, name: branch.name, parentID: parent)
            let projects = [row(project.id), row(outside, folder: other.id)] + blocked
            let meta = Dictionary(uniqueKeysWithValues: tags.map {
                ($0.id, OmniCatalog.TagMeta(status: $0 == dropped ? .dropped : .active, allowsNextAction: true))
            })
            return OmniCatalog(folders: [root, other, nested], projects: projects, taskIDs: [], parents: [:],
                               tags: tags, plannedDates: [:], displayOnly: [], completionStates: [:], taskMeta: [:],
                               mutuallyExclusiveTagIDs: [group.id], droppedTagIDs: [dropped.id],
                               capabilities: .init(planned: true), tagMeta: meta)
        }

        static var selected: MeetingProjectOptions {
            var options = MeetingProjectOptions()
            options.customerID = root.id
            options.projectID = project.id
            options.tagIDs = [tag.id]
            options.planned = planned
            options.due = due
            options.estimatedMinutes = estimate
            return options
        }
    }

    private func withStore(_ body: (PlanStore, OmniCatalog) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let catalog = Sample.catalog()
        try store.mergeSnapshot(.init(items: [], catalog: catalog), links: [])
        try body(store, catalog)
    }

    @Test func choicesRespectWorkAndCustomerEvenWhenNamesMatch() throws {
        let catalog = Sample.catalog()
        let work = PlanWorkScope(includedFolders: [Sample.root.id])
        #expect(try Options.projects(catalog: catalog, work: work) == [Sample.project])
        #expect(try Options.projects(catalog: catalog, work: .init(), customerID: Sample.root.id) == [Sample.project])
        #expect(throws: Problem.self) {
            try Options.projects(catalog: catalog, work: work, customerID: Sample.other.id)
        }
        let tags = try Options.tags(catalog: catalog)
        #expect(tags.contains(Sample.tag) && tags.contains(Sample.sibling))
        #expect(!tags.contains(Sample.dropped) && !tags.contains(Sample.child))
    }

    @Test func previewAndPayloadAgreeAndOnlySelectedTitleLeavesTheNote() throws {
        try withStore { store, catalog in
            let version = store.generation
            let options = Sample.selected
            let summary = try options.summary(catalog: catalog)
            for part in Sample.project.path + Sample.tag.path { #expect(summary.contains(part)) }
            for date in [Sample.planned, Sample.due] {
                #expect(summary.contains(date.formatted(date: .numeric, time: .standard)))
            }
            #expect(summary.contains("\(Sample.estimate) 分钟"))
            let action = try #require(MeetingActions.parse(Sample.body).first)
            let change = try options.change(title: action.title, store: store)
            try change.validate()
            #expect(change.id == nil && change.before == nil && change.note == nil)
            #expect(change.after.title == Sample.title && change.after.projectID == Sample.project.id)
            #expect(change.after.parentID == nil && !change.after.completed && change.after.recurrence == nil)
            #expect(change.after.tagIDs == options.tagIDs && change.after.estimatedMinutes == Sample.estimate)
            #expect(change.after.planned == Sample.planned && change.after.due == Sample.due)
            let route = try #require(change.execution)
            #expect(route.source == nil)
            #expect(route.destination == ExecutionRoute.Project(id: Sample.project.id, name: Sample.project.name,
                                                               folders: [Sample.branch.id, Sample.root.id],
                                                               modified: Sample.modified))
            try route.verify(catalog)
            #expect(throws: Problem.self) { try route.verify(Sample.catalog(parent: Sample.other.id)) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            let data = try encoder.encode(change)
            let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(payload.keys) == Sample.payloadKeys)
            #expect(!String(decoding: data, as: UTF8.self).contains(Sample.privateText))
            #expect(store.generation == version && store.items.isEmpty && store.taskLinks.items.isEmpty)
        }
    }

    @Test func hostChecksRevisionBeforeWriteAndStillAcceptsLegacyRoutes() throws {
        try withStore { store, _ in
            let change = try Sample.selected.change(title: Sample.title, store: store)
            let destination = try #require(change.execution?.destination)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            let input = try JSONSerialization.jsonObject(with: encoder.encode(destination))
            let context = try #require(JSContext())
            context.evaluateScript(Sample.host)
            context.evaluateScript(ExecutionRoute.script)
            let probe = try #require(context.evaluateScript(Sample.probe))
            let result = try #require(probe.call(withArguments: [input])?.toDictionary() as? [String: Bool])
            #expect(context.exception == nil)
            #expect(result == Sample.expectedChecks)
        }
    }

    @Test func invalidDestinationsNeverFallBackToInbox() throws {
        try withStore { store, catalog in
            let invalid: [String?] = [nil, "", Sample.malformed, Sample.missing, Sample.outside]
            for id in invalid + Sample.blocked.map({ Optional($0.id) }) {
                var options = Sample.selected
                options.projectID = id
                #expect(throws: Problem.self) { try options.summary(catalog: catalog) }
                #expect(throws: Problem.self) { try options.change(title: Sample.title, store: store) }
            }
        }
    }

    @Test func invalidFieldsAreRejectedBeforeConfirmationAndCreation() throws {
        try withStore { store, catalog in
            let mutations: [(inout Options) -> Void] = [
                { $0.customerID = Sample.missing },
                { $0.tagIDs = [Sample.malformed] }, { $0.tagIDs = [Sample.missing] },
                { $0.tagIDs = [Sample.tag.id, Sample.tag.id] }, { $0.tagIDs = [Sample.child.id] },
                { $0.tagIDs = [Sample.tag.id, Sample.sibling.id] },
                { $0.tagIDs = (.zero...Options.tagLimit).map { String($0) } },
                { $0.planned = .distantFuture }, { $0.due = .distantPast },
                { $0.due = Sample.planned.addingTimeInterval(-GanttSlotPlan.secondsPerMinute) },
                { $0.estimatedMinutes = .zero },
                { $0.estimatedMinutes = PlanCapacitySettings.estimatedRange.upperBound + OmniWritePolicy.one }
            ]
            for mutate in mutations {
                var options = Sample.selected
                mutate(&options)
                #expect(throws: Problem.self) { try options.summary(catalog: catalog) }
                #expect(throws: Problem.self) { try options.change(title: Sample.title, store: store) }
            }
            for title in ["", Sample.body, Sample.longTitle] {
                #expect(throws: Problem.self) { try Sample.selected.change(title: title, store: store) }
            }
            var unsupported = catalog
            unsupported.capabilities?.planned = false
            try store.mergeSnapshot(.init(items: [], catalog: unsupported), links: [])
            #expect(throws: Problem.self) { try Sample.selected.summary(catalog: unsupported) }
            #expect(throws: Problem.self) { try Sample.selected.change(title: Sample.title, store: store) }
            var dueOnly = Sample.selected
            dueOnly.planned = nil
            let change = try dueOnly.change(title: Sample.title, store: store)
            #expect(change.after.planned == nil && change.after.due == Sample.due)
        }
    }

    @Test func missingCatalogChangedWorkScopeOrExternalRevisionStopsCreation() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        var options = Options()
        options.projectID = Sample.project.id
        #expect(throws: Problem.self) { try options.change(title: Sample.title, store: store) }
        try store.mergeSnapshot(.init(items: [], catalog: Sample.catalog()), links: [])
        let minimal = try options.change(title: Sample.title, store: store)
        try minimal.validate()
        #expect(minimal.after.tagIDs.isEmpty && minimal.after.estimatedMinutes == nil)
        #expect(minimal.after.planned == nil && minimal.after.due == nil)
        var preferences = store.preferences
        preferences.workScope = .init(excludedFolders: [Sample.root.id])
        try store.configure(preferences)
        #expect(throws: Problem.self) { try options.change(title: Sample.title, store: store) }
        preferences.workScope = .init()
        try store.configure(preferences)
        _ = try options.change(title: Sample.title, store: store)
        try PlanStore(home: home).save(PlanItem(title: Sample.privateText), replacing: nil)
        #expect(throws: Problem.self) { try options.change(title: Sample.title, store: store) }
    }
}
