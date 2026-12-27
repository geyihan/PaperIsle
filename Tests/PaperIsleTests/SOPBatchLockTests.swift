import Foundation
import Testing
@testable import PaperIsle

@MainActor
@Suite("模板批次锁定目标")
struct SOPBatchLockTests {
    @Test func validationOnlyAppliesToTheSameReviewProjectAndAncestorSelection() async throws {
        try await SOPFixture.run { model, entry in
            typealias Check = SOPPreviewSheet.SelectionCheck
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let state = try SOPJournal(home: model.files.home).read()
            let id = UUID(), project = SOPFixture.project
            let other = try #require(preview.projects.options.first { $0.id != project })
            let selection = Set(preview.outline.nodes.map(\.id))
            let valid = Check(review: id, projects: [project], selected: selection)
            try await valid.evaluate(preview, snapshot: state)
            #expect(valid != Check(review: UUID(), projects: [project], selected: selection))
            #expect(valid != Check(review: id, projects: [other.id], selected: selection))
            let child = try #require(preview.outline.nodes.first { $0.parentID != nil })
            let partial = Check(review: id, projects: [project], selected: [child.id])
            #expect(valid != partial)
            await #expect(throws: (any Error).self) { try await partial.evaluate(preview, snapshot: state) }
            await #expect(throws: (any Error).self) { try await valid.evaluate(preview, snapshot: nil) }
            #expect(try SOPJournal(home: model.files.home).read() == state)
        }
    }

    @Test(arguments: [false, true])
    func newlyAttachedForeignTaskBlocksLockedRecovery(supplement: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home)
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let target = SOPFixture.project
            let other = try #require(preview.projects.options.first { $0.id != target })
            let selection = Set(preview.outline.nodes.map(\.id))
            let active = try host.journal.begin(host.journal.read(), preview: preview, project: target,
                                                selection: selection, model: model)
            let task = PlanItem(title: "其他项目任务", key: supplement ? nil : entry.id, project: other,
                                materials: supplement ? [.init(key: entry.id, anchor: nil)] : nil)
            try model.plans.save(task, replacing: nil)
            #expect(ProjectTemplateNote.conflicts(entry.id, project: target, items: model.plans.items))
            #expect(!ProjectTemplateNote.conflicts(entry.id, project: other.id, items: model.plans.items))
            // Use the refreshed generation so failure cannot be explained by a stale preview.
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let session = SOPSession(model: model, customer: nil, writer: host.writer("{}"), reader: host.reader(),
                                     preview: fresh, lockedProject: target)
            session.open()
            defer { session.cancel() }
            if let resume = session.start(.resume) { await resume.value }
            #expect(session.review == nil && session.problem != nil)
            #expect(try host.journal.read() == active)
            #expect(host.history.isEmpty)
        }
    }

    @Test func projectCannotBeSwappedOrForeignRunClosed() async throws {
        try await SOPFixture.run { model, entry in
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let host = SOPDispatchTests.Host(model.files.home)
            let session = SOPSession(model: model, customer: nil, writer: host.writer("{}"), reader: host.reader(),
                                     preview: preview, lockedProject: SOPFixture.project)
            defer { session.cancel() }
            session.open()
            let id = try #require(session.review?.id)
            let target = try #require(preview.projects.options.first { $0.id != SOPFixture.project })
            let selection = Set(preview.outline.nodes.map(\.id))
            let job = try #require(session.start(.begin(id, [target.id], selection)))
            await job.value
            #expect(session.problem != nil)
            let journal = host.journal
            let other = try journal.begin(journal.read(), preview: preview, project: target.id,
                                          selection: selection, model: model)
            let next = SOPSession(model: model, customer: nil, writer: host.writer("{}"), reader: host.reader(),
                                  preview: preview, lockedProject: SOPFixture.project)
            next.open()
            defer { next.cancel() }
            #expect(next.review == nil && next.snapshot == nil && next.problem != nil)
            #expect(try journal.read() == other)
            #expect(host.history.isEmpty)
        }
    }
}
