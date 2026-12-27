import Foundation
import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@Suite("SOP 确认与中断恢复", .serialized)
@MainActor
struct SOPSessionTests {
    private typealias Host = SOPDispatchTests.Host
    private typealias Review = SOPSession.Review

    private func session(_ model: Workspace, host: Host, id: String = "root", count: Int = 1) -> SOPSession {
        let state = SOPSession(model: model, customer: nil, writer: host.writer("{\"id\":\"\(id)\"}"),
                               reader: host.reader(count))
        state.open()
        return state
    }

    private func perform(_ action: SOPSession.Action, on session: SOPSession) async throws {
        let job = try #require(session.start(action))
        #expect(session.busy && session.review == nil)
        await job.value
        #expect(!session.busy)
    }

    private func select(_ entry: Entry, session: SOPSession) async throws -> Review {
        try await perform(.choose(entry), on: session)
        let view = try #require(session.review)
        let selected = Set(view.nodes.prefix(2).map(\.id))
        try await perform(.begin(view.id, [SOPFixture.project], selected), on: session)
        return try #require(session.review)
    }

    @Test func unrelatedCustomerCannotDiscardAnotherRun() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let original = session(model, host: host)
            let pending = try await select(entry, session: original)
            let run = try #require(pending.run)
            let other = SOPSession(model: model, customer: .init(folderID: "other"),
                                   writer: host.writer("{}"), reader: host.reader())
            other.open()
            defer { original.cancel(); other.cancel() }
            #expect(!other.mayFinish)
            try await perform(.finish(run.id), on: other)
            #expect(try host.journal.read().run == run)
            #expect(other.problem != nil && host.history.isEmpty)
        }
    }

    private func render(_ session: SOPSession) {
        for (scheme, width) in [(ColorScheme.light, SOPPreviewSheet.UI.compactWidth),
                                (ColorScheme.dark, SOPPreviewSheet.UI.width)] {
            let sheet = SOPPreviewSheet(session: session)
            let host = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme).frame(width: width))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width == width && host.fittingSize.height == SOPPreviewSheet.UI.height)
        }
    }

    @Test func cancellationDoubleClickAndRestartOnlyCreateExplicitlyConfirmedSteps() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let first = session(model, host: host)
            let selection = try await select(entry, session: first)
            #expect(first.visible(selection) && selection.nodes.count == 2)
            #expect(selection.next?.title == "交付" && host.history.isEmpty)
            render(first)
            let cancelled = try #require(first.start(.submit(selection.id)))
            first.cancel()
            await cancelled.value
            #expect(first.snapshot?.run?.pending == nil && host.history.isEmpty)
            try await perform(.resume, on: first)
            let current = try #require(first.review)
            let job = try #require(first.start(.submit(current.id)))
            #expect(first.start(.submit(current.id)) == nil)
            await job.value
            #expect(first.problem == nil && first.review?.next?.title == "复核")
            #expect(host.history == ["交付@-", "read@root"])

            let resumed = session(model, host: host, id: "first", count: 2)
            #expect(resumed.review == nil && resumed.snapshot?.run?.confirmed == ["root"])
            try await perform(.resume, on: resumed)
            let next = try #require(resumed.review)
            #expect(next.next?.title == "复核" && host.history.count == 2)
            try await perform(.submit(next.id), on: resumed)
            let done = try #require(resumed.review)
            #expect(done.next == nil && done.run?.complete == true && resumed.visible(done))
            render(resumed)
            let stale = try #require(first.review)
            try await perform(.submit(stale.id), on: first)
            #expect(first.review == nil && first.problem != nil)
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first"])
            let run = try #require(done.run)
            try await perform(.finish(run.id), on: resumed)
            #expect(try host.journal.read().run == nil)
            #expect(model.plans.items.count == 2 && model.taskLinks.items.isEmpty)
        }
    }

    @Test func stalePreviewAndRevocationCannotSubmit() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let first = session(model, host: host)
            let original = try await select(entry, session: first)
            try await perform(.resume, on: first)
            try await perform(.submit(original.id), on: first)
            #expect(first.review == nil && first.problem != nil)
            try await perform(.resume, on: first)
            let ready = try #require(first.review)
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            #expect(!first.visible(ready))
            try await perform(.submit(ready.id), on: first)
            #expect(host.history.isEmpty && first.review == nil)
            #expect(try host.journal.read().run == original.run)
        }
    }

    private func refresh(_ model: Workspace, added: Date?, title: String = "交付", id: String = "root",
                         parent: String? = nil) throws {
        let ancestor = parent.map { [$0] } ?? []
        let items = (ancestor + [id]).map(ActionFixture.item)
        let edges = parent.map { [id: $0] } ?? [:]
        var catalog = ActionFixture.catalog(items, parents: edges)
        catalog.taskMeta?[id]?.addedAt = added
        let records = items.compactMap { row -> OmniPlanRecord? in
            guard let key = row.remoteID else { return nil }
            return .init(id: key, title: key == id ? title : key, project: ActionFixture.facet, tags: [],
                         planned: nil, due: nil, completed: nil, status: .open)
        }
        try model.plans.mergeSnapshot(.init(items: records, catalog: catalog), links: [])
    }

    @Test(arguments: [true, false])
    func pendingRequiresExplicitLinkAndPostWriteSyncWithoutAnyHostCall(receipt: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home), journal = host.journal
            let initial = session(model, host: host)
            let ready = try await select(entry, session: initial)
            let reserved = try journal.reserve(journal.read(), preview: ready.preview, model: model)
            if receipt { _ = try journal.record("root", for: reserved) }
            let before = try journal.read()
            let pending = try #require(before.run)
            let resumed = session(model, host: host)
            try await perform(.resume, on: resumed)
            render(resumed)
            let first = try #require(resumed.review)
            try await perform(.submit(first.id), on: resumed)
            try await perform(.finish(pending.id), on: resumed)
            #expect(try journal.read() == before)
            let url = TaskLinkPolicy.remotePrefix + "root"
            let arguments = ["", "root", url + ".4", url + "?task=other", url + "\n", url]
            for link in arguments {
                await #expect(throws: (any Error).self) {
                    try await journal.reconcile(before, link: link, preview: ready.preview, model: model)
                }
            }
            try refresh(model, added: .now)
            try await perform(.resume, on: resumed)
            let review = try #require(resumed.review)
            try await perform(.match(review.id, url), on: resumed)
            #expect(resumed.problem == nil && resumed.review?.next?.title == "复核")
            let matched = try #require(journal.read().run)
            #expect(matched.pending == nil && matched.confirmed == ["root"])
            #expect(matched.instances.first == model.plans.items.first?.reviewIdentity)
            try await perform(.match(review.id, url), on: resumed)
            #expect(try journal.read().run == matched)
            #expect(host.history.isEmpty && model.taskLinks.items.isEmpty)
        }
    }

    @Test func manualLinkRefusesUnverifiedOrOlderDuplicatesWrongParentAndWrongReceipt() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home), journal = host.journal
            let ready = try await select(entry, session: session(model, host: host))
            let reserved = try journal.reserve(journal.read(), preview: ready.preview, model: model)
            let url = TaskLinkPolicy.remotePrefix + "root"
            for scenario in ["missing date", "prior task", "near duplicate", "parent", "title", "wrong receipt"] {
                var candidate = reserved
                switch scenario {
                case "missing date": try refresh(model, added: nil)
                case "prior task": try refresh(model, added: Date.now.addingTimeInterval(-60))
                case "near duplicate":
                    let reservedAt = try #require(reserved.run?.pending?.reservedAt)
                    try refresh(model, added: reservedAt.addingTimeInterval(-0.001))
                case "parent": try refresh(model, added: .now, parent: "other")
                case "title": try refresh(model, added: .now, title: "不同标题")
                default:
                    try refresh(model, added: .now)
                    candidate = try journal.record("other", for: reserved)
                }
                let preview = try await SOPPreview.prepare(entry, in: model, customer: nil, inspecting: true)
                await #expect(throws: (any Error).self) {
                    try await journal.reconcile(candidate, link: url, preview: preview, model: model)
                }
                #expect(try journal.read() == candidate)
            }
            #expect(host.history.isEmpty)
        }
    }

    @Test func cannotMatchWhileAnotherWriterOwnsTheLeaseOrHasNotVerified() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home), journal = host.journal
            let ready = try await select(entry, session: session(model, host: host))
            let reserved = try journal.reserve(journal.read(), preview: ready.preview, model: model)
            let observed = try journal.record("root", for: reserved)
            try refresh(model, added: .now)
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil, inspecting: true)
            let checkpoint = OmniWriteCheckpoint(home: model.files.home)
            let url = TaskLinkPolicy.remotePrefix + "root"
            let token: Data
            do {
                let lease = try checkpoint.acquire()
                defer { withExtendedLifetime(lease) {} }
                await #expect(throws: (any Error).self) {
                    try await journal.reconcile(observed, link: url, preview: preview, model: model)
                }
                token = try lease.reserve()
            }
            await #expect(throws: (any Error).self) {
                try await journal.reconcile(observed, link: url, preview: preview, model: model)
            }
            #expect(try checkpoint.pending() == token)
            #expect(try journal.read() == observed)
            try checkpoint.acquire().clear(token)
            let result = try await journal.reconcile(observed, link: url, preview: preview, model: model)
            #expect(result.run?.confirmed == ["root"] && host.history.isEmpty)
        }
    }

    @Test func fullPlanStillAllowsReadOnlyProgressButNotNewSelection() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let ready = try await select(entry, session: session(model, host: host))
            let run = try #require(ready.run)
            let original = ready.preview
            let full = try SOPProjects(items: Array(repeating: PlanItem(title: "容量"), count: PlanPolicy.maxItems),
                                       catalog: model.plans.catalog, work: .init(), customer: nil, inspecting: true)
            let view = SOPPreview(source: original.source, outline: original.outline, projects: full,
                                  customer: nil, version: original.version, permit: original.permit)
            #expect(full.capacity == 0 && (try? run.nodes(in: view)) == ready.nodes)
            #expect(throws: (any Error).self) {
                try view.selected(projectIDs: [run.project], nodes: Set(run.steps.map(\.position)))
            }
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(host.journal.read(), preview: view, model: model,
                                             writer: host.writer("{}"), reader: host.reader())
            }
            #expect(host.history.isEmpty && !model.omniWrites.busy)
            #expect(try host.journal.read().run == run)
        }
    }

    @Test func changedSourceOrArchiveBlocksRestartWithoutLeakingTitles() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let first = session(model, host: host)
            let selection = try await select(entry, session: first)
            var changed = entry.doc
            changed.body += "\n- 新增"
            _ = try LibraryStore.save(changed, in: entry.library)
            let reopened = session(model, host: host)
            try await perform(.resume, on: reopened)
            #expect(reopened.review == nil && reopened.problem?.contains(entry.doc.title) == false)
            #expect(try host.journal.read().run == selection.run)
            let path = model.files.home.appending(path: SOPJournal.Policy.file)
            let corrupt = Data("invalid".utf8)
            try corrupt.write(to: path)
            let blocked = session(model, host: host)
            #expect(blocked.problem != nil && blocked.snapshot == nil && blocked.start(.choose(entry)) == nil)
            #expect(try Data(contentsOf: path) == corrupt)
            #expect(host.history.isEmpty)
        }
    }
}
