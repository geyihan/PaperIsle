import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("会议行动项状态回流")
struct MeetingActionStateTests {
    private typealias State = MeetingActionState
    private typealias Row = MeetingReconciliation.Row
    private typealias Locator = MeetingActionLocator
    private typealias F = ActionFixture

    private enum Sample {
        static let title = "核对样稿", task = "sample-task", parent = "sample-parent"
        static let body = [MeetingNotePolicy.actions, "- [ ] " + title, "- [x] " + title].joined(separator: "\n")
        static let done = PlanItem(title: title, status: .done, completed: F.now)
    }

    private func row(_ item: PlanItem, checked: Bool = false, status: MeetingReconciliation.Status = .bound,
                     location: Locator.Resolution? = nil) throws -> Row {
        let source = try #require(Locator.parse(Sample.body).first { $0.checked == checked })
        let visible = status == .bound || status == .claimable || status == .moved
        return Row(id: UUID(), line: source.id, location: location ?? .exact(source),
                   remote: item.origin == .omniFocus, status: status, taskTitle: visible ? item.title : nil,
                   project: visible ? item.project?.name : nil, instance: visible ? item.reviewIdentity : nil,
                   choices: [])
    }

    private func state(_ row: Row, items: [PlanItem], catalog: OmniCatalog? = nil) throws -> State {
        let values = try State.all(rows: [row], items: items, catalog: catalog)
        let result = try #require(values[row.id])
        #expect(!result.label.isEmpty)
        return result
    }

    @Test func sameTitleRowsFollowTheirOwnInstancesInEitherDirection() throws {
        let done = Sample.done, open = PlanItem(title: Sample.title)
        let check = try row(done), reopen = try row(open, checked: true)
        let values = try State.all(rows: [check, reopen], items: [open, done], catalog: nil)
        #expect(Set(values.keys) == [check.id, reopen.id])
        #expect(values[check.id]?.desiredChecked == true)
        #expect(values[reopen.id]?.desiredChecked == false)
        let unchanged = try state(row(open), items: [open])
        let finished = try state(row(done, checked: true), items: [done])
        #expect(unchanged.desiredChecked == nil && finished.desiredChecked == nil)
        #expect(unchanged.label != values[reopen.id]?.label && unchanged.label != finished.label)
        let dropped = PlanItem(title: Sample.title, status: .cancelled)
        let cancelled = try state(row(dropped, checked: true), items: [dropped])
        #expect(cancelled.desiredChecked == nil && cancelled.label != unchanged.label)
    }

    @Test func uncertainLocationsAndUnconfirmedLinksStayReadOnly() throws {
        let item = Sample.done
        let source = try #require(Locator.parse(Sample.body).first)
        for location in [Locator.Resolution.candidate(source), .missing, .ambiguous] {
            #expect(try state(row(item, location: location), items: [item]).desiredChecked == nil)
        }
        var labels = [MeetingReconciliation.Status: String]()
        for status in [MeetingReconciliation.Status.claimable, .moved, .missing, .pending,
                       .restricted, .unsynced, .orphaned, .replaced] {
            let result = try state(row(item, status: status), items: [item])
            #expect(result.desiredChecked == nil && !result.label.contains(item.title))
            labels[status] = result.label
        }
        #expect(labels[.missing] != labels[.pending] && labels[.restricted] != labels[.pending])
    }

    @Test func remoteCompletionNeedsADateAndTheSameExecution() throws {
        var item = F.item(Sample.task)
        item.status = .done
        let linked = try row(item)
        var catalog = F.catalog([item])
        catalog.taskMeta?[Sample.task] = .init(availability: .completed)
        #expect(try state(linked, items: [item], catalog: catalog).desiredChecked == nil)
        item.completed = F.now
        #expect(try state(linked, items: [item], catalog: catalog).desiredChecked == true)
        #expect(try state(linked, items: [item]).desiredChecked == nil)
        var legacy = catalog
        legacy.completionStates = nil
        #expect(try state(linked, items: [item], catalog: legacy).desiredChecked == nil)
        item.reviewID = UUID()
        #expect(try state(linked, items: [item], catalog: catalog).desiredChecked == nil)
    }

    @Test func remoteCompletionMustAgreeWithAvailableMetadataInBothDirections() throws {
        let open = F.item(Sample.task)
        var done = open
        done.status = .done
        done.completed = F.now
        let check = try row(done), reopen = try row(open, checked: true)
        var catalog = F.catalog([open])
        for value in [OmniCatalog.OmniAvailability.available, .next, .blocked, .dueSoon, .overdue, .dropped] {
            catalog.taskMeta?[Sample.task] = .init(availability: value)
            #expect(try state(check, items: [done], catalog: catalog).desiredChecked == nil)
        }
        catalog.taskMeta?[Sample.task] = .init(availability: .completed)
        #expect(try state(reopen, items: [open], catalog: catalog).desiredChecked == nil)
        #expect(try state(check, items: [done], catalog: catalog).desiredChecked == true)
        catalog.taskMeta = nil
        #expect(try state(check, items: [done], catalog: catalog).desiredChecked == true)
        #expect(try state(reopen, items: [open], catalog: catalog).desiredChecked == false)
    }

    @Test func inheritedAndHistoricalCompletionsCannotCheckTheSource() throws {
        var task = F.item(Sample.task), parent = F.item(Sample.parent)
        task.status = .done
        task.completed = F.now
        parent.status = .done
        parent.completed = F.now
        let items = [task, parent], linked = try row(task)
        var catalog = F.catalog(items, parents: [Sample.task: Sample.parent])
        for id in catalog.taskIDs { catalog.taskMeta?[id] = .init(availability: .completed) }
        let inherited = try state(linked, items: items, catalog: catalog)
        #expect(inherited.desiredChecked == nil)
        catalog.completionStates?[Sample.parent] = .init(repeating: false, past: true, modified: nil)
        let historical = try state(linked, items: items, catalog: catalog)
        #expect(historical.desiredChecked == nil && historical.label != inherited.label)
    }

    @Test func closedProjectsAndRepeatingAncestorsBlockReopening() throws {
        let task = F.item(Sample.task), parent = F.item(Sample.parent)
        let linked = try row(task, checked: true), items = [task, parent]
        let catalog = F.catalog(items, parents: [Sample.task: Sample.parent])
        #expect(try state(linked, items: items, catalog: catalog).desiredChecked == false)
        for id in catalog.taskIDs {
            var contradictory = catalog
            contradictory.taskMeta?[id] = .init(availability: .completed)
            #expect(try state(linked, items: items, catalog: contradictory).desiredChecked == nil)
        }
        var repeating = catalog
        repeating.completionStates?[Sample.parent] = .init(repeating: true, past: false, modified: nil)
        #expect(try state(linked, items: items, catalog: repeating).desiredChecked == nil)
        let project = try #require(catalog.projects.first { $0.id == F.facet.id })
        for status in [OmniCatalog.ProjectStatus.done, .dropped, .active] {
            var changed = project
            changed.status = status
            changed.repeating = status == .active
            let blocked = OmniCatalog(folders: catalog.folders, projects: [changed], taskIDs: catalog.taskIDs,
                                      parents: catalog.parents, tags: catalog.tags, plannedDates: catalog.plannedDates,
                                      displayOnly: catalog.displayOnly, completionStates: catalog.completionStates,
                                      taskMeta: catalog.taskMeta)
            #expect(try state(linked, items: items, catalog: blocked).desiredChecked == nil)
        }
    }

    @Test func duplicateInputsFailBeforeReturningAnyState() throws {
        let item = Sample.done, linked = try row(item)
        #expect(throws: Problem.self) { try State.all(rows: [linked, linked], items: [item], catalog: nil) }
        #expect(throws: Problem.self) { try State.all(rows: [linked], items: [item, item], catalog: nil) }
    }
}
