import Foundation
import SwiftUI
import Testing
import IsleCore
@testable import IsleStorage
@testable import PaperIsle

@Suite("本机计划授权确认")
@MainActor
struct MCPPlanAuthorizationTests {
    private typealias Session = MCPPlanAuthorization
    private typealias Registry = MCPAccess.Registry

    private enum PrivateSchedule {
        static let hours = [9, 18]
        static let minutes = PlanClock.minutesPerHour
        static let privateFields = ["scheduleParts", "workLog", "actualMinutes"]
    }

    private func session(_ model: Workspace) throws -> (Registry, Session) {
        let registry = Registry(home: model.files.home)
        let client = try registry.issue(name: "合成客户端").client
        return (registry, try Session.load(client: client, registry: registry, home: model.files.home))
    }

    private var selection: Session.Choices {
        .init(projects: [SOPFixture.project], rights: [.tasks, .review])
    }

    @Test func previewRequiresConfirmation() async throws {
        try await SOPFixture.run { model, entry in
            let (registry, access) = try session(model)
            let original = try registry.catalog()
            let plan = model.files.home.appending(path: PlanArchivePolicy.file)
            let bytes = try Data(contentsOf: plan)
            let scope = try await access.prepare(in: model, customerID: nil)
            #expect(!Session.Choices().ready)
            #expect(!access.slot.hasRecord)
            #expect(throws: Problem.self) { try scope.preview(.init()) }
            let review = try scope.preview(selection)
            #expect(review.export.projects.count == 1)
            #expect(try registry.currentPlan(for: access.client) == nil)
            try await review.confirm(in: model)
            let saved = try #require(try registry.currentPlan(for: access.client))
            #expect(saved.content == review.export)
            #expect(saved.grant.capabilities == selection.rights)
            await #expect(throws: Problem.self) { try await review.confirm(in: model) }
            #expect(try registry.currentPlan(for: access.client) == saved)
            let current = try Session.load(client: access.client, registry: registry, home: model.files.home)
            #expect(current.active == saved.grant)
            #expect(current.activeProjects == saved.content.projects)
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            await #expect(throws: Problem.self) { try await current.prepare(in: model, customerID: nil) }
            try current.revoke()
            #expect(try registry.currentPlan(for: access.client) == nil)
            #expect(try registry.catalog() == original)
            #expect(try Data(contentsOf: plan) == bytes)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test("分段和计时使旧授权失效，重新授权仍只输出末级任务标题和状态")
    func scheduleAndTimeRecordsRemainPrivate() async throws {
        try await SOPFixture.run { model, _ in
            let store = model.plans, home = model.files.home
            let record = OmniPlanRecord(id: "remote", title: "授权任务", project: ActionFixture.facet,
                                        tags: [], planned: nil, due: nil, completed: nil, status: .open)
            let catalog = ActionFixture.catalog([ActionFixture.item(record.id)])
            try store.mergeSnapshot(OmniSnapshot(items: [record], catalog: catalog), links: [])
            await store.syncActivity.waitForComparison()
            let local = PlanItem(title: "本机分段", project: record.project, estimatedMinutes: PrivateSchedule.minutes)
            try store.save(local, replacing: nil)
            let remote = try #require(store.items.first { $0.remoteID == record.id })
            let registry = Registry(home: home)
            let issued = try registry.issue(name: "时间隔离")
            let key = try #require(MCPAccess.Key(issued.token))
            let initial = try Session.load(client: issued.client, registry: registry, home: home)
            let scope = try await initial.prepare(in: model, customerID: nil)
            let oldPreview = try scope.preview(selection)
            let parts = PrivateSchedule.hours.map {
                PlanSchedulePart(day: ActionFixture.now, clock: PlanClock(hour: $0, minute: .zero),
                                 minutes: PrivateSchedule.minutes / PrivateSchedule.hours.count)
            }
            _ = try store.saveScheduleParts(parts, for: local, version: store.generation, reason: "分段练习")
            await #expect(throws: Problem.self) { try await oldPreview.confirm(in: model) }

            let fresh = try Session.load(client: issued.client, registry: registry, home: home)
            let current = try await fresh.prepare(in: model, customerID: nil)
            let choices = Session.Choices(projects: selection.projects, rights: [.review, .tasks, .proposals])
            try await current.preview(choices).confirm(in: model)
            let request = try registry.authorize(key)
            try request.pinPlan()
            let snapshot = try #require(try request.plan())
            let project = try #require(snapshot.content.projects.first)
            let proposal = try MCPAccess.PlanProposal(id: UUID(), revision: snapshot.grant.generation,
                                                      project: project.id, title: "旧提案")
            let part = try #require(parts.first)
            let span = try part.interval()
            let session = PlanWorkSession(kind: .manual, spans: [.init(start: span.start, end: span.end)])
            _ = try store.recordWork(session, for: remote, version: store.generation)
            #expect(throws: Problem.self) { try registry.currentPlan(for: issued.client) }
            #expect(throws: Problem.self) { try request.submitProposal(proposal) }
            #expect(try MCPProposalDrafts.load(home: home).isEmpty)

            let renewed = try Session.load(client: issued.client, registry: registry, home: home)
            let review = try await renewed.prepare(in: model, customerID: nil)
            try await review.preview(choices).confirm(in: model)
            let saved = try #require(try registry.currentPlan(for: issued.client))
            #expect(saved.content.tasks.map(\.title) == [record.title])
            #expect(saved.content.projects.first?.summary == .init(open: 1, completed: 0))
            let data = try JSONEncoder().encode(saved)
            let hidden = [local.title, session.id.uuidString] + PrivateSchedule.privateFields + parts.map(\.id.uuidString)
            for field in hidden {
                #expect(data.range(of: Data(field.utf8)) == nil)
            }
        }
    }

    @Test func permissionAndSourceChanges() async throws {
        try await SOPFixture.run { model, _ in
            let (registry, access) = try session(model)
            await #expect(throws: Problem.self) { try await access.prepare(in: model, customerID: UUID()) }
            let scope = try await access.prepare(in: model, customerID: nil)
            let preview = try scope.preview(selection)
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
            #expect(try registry.currentPlan(for: access.client) == nil)
            let fresh = try await access.prepare(in: model, customerID: nil)
            let changed = try fresh.preview(selection)
            let plan = model.files.home.appending(path: PlanArchivePolicy.file)
            let bytes = try Data(contentsOf: plan)
            try bytes.write(to: plan, options: .atomic)
            await #expect(throws: Problem.self) { try await changed.confirm(in: model) }
            #expect(try registry.currentPlan(for: access.client) == nil)
        }
    }

    @Test func clientRemovedOrWrongHome() async throws {
        try await SOPFixture.run { model, _ in
            let (registry, access) = try session(model)
            let scope = try await access.prepare(in: model, customerID: nil)
            let preview = try scope.preview(selection)
            let otherHome = try CompleteAwaitTests.home()
            defer { try? FileManager.default.removeItem(at: otherHome) }
            #expect(throws: Problem.self) {
                try Session.load(client: access.client, registry: registry, home: otherHome)
            }
            try registry.remove(access.client)
            await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
            #expect(try registry.catalog().clients.isEmpty)
        }
    }

    @Test func oldPreviewCannotUndoRevoke() async throws {
        try await SOPFixture.run { model, _ in
            let (registry, access) = try session(model)
            let scope = try await access.prepare(in: model, customerID: nil)
            try await scope.preview(selection).confirm(in: model)
            let current = try Session.load(client: access.client, registry: registry, home: model.files.home)
            let refresh = try await current.prepare(in: model, customerID: nil)
            let pending = try refresh.preview(selection)
            try current.revoke()
            await #expect(throws: Problem.self) { try await pending.confirm(in: model) }
            #expect(try registry.currentPlan(for: access.client) == nil)
        }
    }

    @Test func activePeerPreventsPublicationUntilItReleasesTheSyncLease() async throws {
        try await SOPFixture.run { model, _ in
            let (registry, access) = try session(model)
            let scope = try await access.prepare(in: model, customerID: nil)
            let preview = try scope.preview(selection)
            let checkpoint = OmniWriteCheckpoint(home: model.files.home)
            do {
                let peer = try checkpoint.acquire()
                defer { withExtendedLifetime(peer) {} }
                #expect(try peer.pending() == nil)
                await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
                #expect(try registry.currentPlan(for: access.client) == nil)
            }
            try await preview.confirm(in: model)
            #expect(try registry.currentPlan(for: access.client)?.content == preview.export)
            #expect(try checkpoint.pending() == nil)
        }
    }

    @Test func interruptedPeerBlocksNewSnapshotsButCannotPreventRevocation() async throws {
        try await SOPFixture.run { model, _ in
            let (registry, access) = try session(model)
            let home = model.files.home
            let initial = try await access.prepare(in: model, customerID: nil)
            try await initial.preview(selection).confirm(in: model)
            let previous = try #require(try registry.currentPlan(for: access.client))
            let current = try Session.load(client: access.client, registry: registry, home: home)
            let scope = try await current.prepare(in: model, customerID: nil)
            let preview = try scope.preview(selection)
            let checkpoint = OmniWriteCheckpoint(home: home)
            let token = try checkpoint.acquire().reserve()
            #expect(!model.omniRefresh.requiresRefresh)
            await #expect(throws: Problem.self) { try await current.prepare(in: model, customerID: nil) }
            #expect(throws: Problem.self) { try scope.preview(selection) }
            await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
            #expect(try registry.currentPlan(for: access.client) == previous)
            let peer = try checkpoint.acquire()
            try current.revoke()
            #expect(try peer.pending() == token)
            #expect(try registry.currentPlan(for: access.client) == nil)
        }
    }

    @Test func cancelledCommitKeepsPreviousSnapshot() async throws {
        try await SOPFixture.run { model, _ in
            let (registry, access) = try session(model)
            let scope = try await access.prepare(in: model, customerID: nil)
            let preview = try scope.preview(selection)
            try await preview.confirm(in: model)
            let previous = try #require(try registry.currentPlan(for: access.client))
            let before = try registry.planSlot(for: access.client)
            #expect(throws: CancellationError.self) {
                try registry.publishPlan(preview.export, capabilities: preview.rights, for: access.client,
                                         replacing: before) { throw CancellationError() }
            }
            #expect(try registry.planSlot(for: access.client) == before)
            #expect(try registry.currentPlan(for: access.client) == previous)
        }
    }

    @Test func onlyExplicitApprovalCreatesLocalDraft() async throws {
        try await SOPFixture.run { model, _ in
            let home = model.files.home
            let plan = home.appending(path: PlanArchivePolicy.file)
            let before = try Data(contentsOf: plan)
            let registry = Registry(home: home)
            let issued = try registry.issue(name: "测试提案")
            let key = try #require(MCPAccess.Key(issued.token))
            let base = try Session.load(client: issued.client, registry: registry, home: home)
            let scope = try await base.prepare(in: model, customerID: nil)
            let preview = try scope.preview(.init(projects: [SOPFixture.project], rights: [.proposals]))
            try await preview.confirm(in: model)
            let access = try Session.load(client: issued.client, registry: registry, home: home)
            let revision = try #require(access.active?.generation)
            let project = try #require(access.activeProjects.first?.id)
            let incoming = try ["外部文本", "拒绝项", "撤权项"].map {
                try MCPAccess.PlanProposal(id: UUID(), revision: revision, project: project, title: $0)
            }
            for item in incoming {
                let request = try registry.authorize(key)
                try request.pinPlan()
                try request.submitProposal(item)
            }
            #expect(try access.pending(home: home) == incoming)
            #expect(throws: Problem.self) { try access.decide(incoming[0], action: .approve(""), home: home) }
            #expect(try MCPProposalDrafts.load(home: home).isEmpty)
            try access.decide(incoming[1], action: .reject, home: home)
            try access.decide(incoming[0], action: .approve("本机修改"), home: home)
            #expect(throws: Problem.self) { try access.decide(incoming[0], action: .approve("重放"), home: home) }
            #expect(try access.pending(home: home) == [incoming[2]])
            try registry.remove(issued.client)
            #expect(throws: Problem.self) { try access.decide(incoming[2], action: .approve("失效"), home: home) }
            let drafts = try MCPProposalDrafts.load(home: home)
            #expect(drafts.map(\.title) == ["本机修改"])
            let draft = try #require(drafts.first)
            try MCPProposalDrafts.change(draft, title: "第二稿", home: home)
            #expect(throws: Problem.self) { try MCPProposalDrafts.change(draft, title: nil, home: home) }
            let current = try #require(try MCPProposalDrafts.load(home: home).first)
            #expect(current.title == "第二稿")
            try MCPProposalDrafts.change(current, title: nil, home: home)
            #expect(try MCPProposalDrafts.load(home: home).isEmpty)
            #expect(try Data(contentsOf: plan) == before)
        }
    }

    @Test func draftAndReceiptInterruptedBetweenWrites() async throws {
        try await SOPFixture.run { model, _ in
            let home = model.files.home
            let registry = Registry(home: home)
            let issued = try registry.issue(name: "中断测试")
            let key = try #require(MCPAccess.Key(issued.token))
            let base = try Session.load(client: issued.client, registry: registry, home: home)
            let scope = try await base.prepare(in: model, customerID: nil)
            try await scope.preview(.init(projects: [SOPFixture.project], rights: [.proposals])).confirm(in: model)
            let access = try Session.load(client: issued.client, registry: registry, home: home)
            let revision = try #require(access.active?.generation)
            let project = try #require(access.activeProjects.first?.id)
            let item = try MCPAccess.PlanProposal(id: UUID(), revision: revision, project: project, title: "原始提案")
            let request = try registry.authorize(key)
            try request.pinPlan()
            try request.submitProposal(item)
            let approved = "已编辑文本"
            let otherHome = try CompleteAwaitTests.home()
            defer { try? FileManager.default.removeItem(at: otherHome) }
            let otherFile = otherHome.appending(path: MCPProposalDrafts.Rule.file)
            #expect(throws: Problem.self) {
                try registry.consumeProposal(item, for: issued.client, at: access.slot) { directory in
                    try MCPProposalDrafts.insertLocked(item, client: issued.client.id, title: approved,
                                                       home: otherHome, lockedDirectory: directory)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: otherFile.path))
            #expect(throws: CancellationError.self) {
                try registry.consumeProposal(item, for: issued.client, at: access.slot) { directory in
                    try MCPProposalDrafts.insertLocked(item, client: issued.client.id, title: approved,
                                                       home: home, lockedDirectory: directory)
                    throw CancellationError()
                }
            }
            #expect(try access.pending(home: home) == [item])
            let saved = try MCPProposalDrafts.load(home: home)
            #expect(saved.map(\.title) == [approved])
            #expect(throws: Problem.self) { try access.decide(item, action: .approve("其他标题"), home: home) }
            #expect(try access.pending(home: home) == [item])
            try access.decide(item, action: .approve(approved), home: home)
            #expect(try access.pending(home: home).isEmpty)
            #expect(try MCPProposalDrafts.load(home: home) == saved)
            let path = home.appending(path: MCPProposalDrafts.Rule.file)
            let raw = try Data(contentsOf: path)
            for value in [item.title, item.id.uuidString, issued.client.id.uuidString, issued.token] {
                #expect(raw.range(of: Data(value.utf8)) == nil)
            }
        }
    }

    @Test func unsafeOrFullDraftArchiveDoesNotConsume() async throws {
        try await SOPFixture.run { model, _ in
            typealias Drafts = MCPProposalDrafts
            let home = model.files.home
            let (registry, base) = try session(model)
            let scope = try await base.prepare(in: model, customerID: nil)
            try await scope.preview(.init(projects: [SOPFixture.project], rights: [.proposals])).confirm(in: model)
            let access = try Session.load(client: base.client, registry: registry, home: home)
            let grant = try #require(access.active)
            let project = try #require(access.activeProjects.first?.id)
            let item = try MCPAccess.PlanProposal(id: UUID(), revision: grant.generation, project: project, title: "待审")
            try registry.enqueue(item, client: base.client, slot: access.slot, grant: grant, audit: {})
            let file = home.appending(path: Drafts.Rule.file)
            let victim = home.appending(path: UUID().uuidString)
            let broken = Data("损坏".utf8)
            try broken.write(to: victim)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: victim)
            #expect(throws: Problem.self) { try access.decide(item, action: .approve(item.title), home: home) }
            #expect(try Data(contentsOf: victim) == broken)
            try FileManager.default.removeItem(at: file)
            try broken.write(to: file)
            #expect(throws: Problem.self) { try access.decide(item, action: .approve(item.title), home: home) }
            #expect(try Data(contentsOf: file) == broken)
            let rows = (0..<Drafts.Rule.capacity).map { index in
                ["id": UUID().uuidString, "title": "合成 \(index)", "receipt": LibraryFormat.sha(Data(String(index).utf8))]
            }
            let archive: [String: Any] = ["schema": Drafts.Rule.schema, "drafts": rows]
            let data = try JSONSerialization.data(withJSONObject: archive, options: [.sortedKeys])
            try data.write(to: file)
            #expect(try Drafts.load(home: home).count == Drafts.Rule.capacity)
            #expect(throws: Problem.self) { try access.decide(item, action: .approve(item.title), home: home) }
            #expect(try Data(contentsOf: file) == data)
            #expect(try access.pending(home: home) == [item])
            try access.decide(item, action: .reject, home: home)
            #expect(try access.pending(home: home).isEmpty)
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test func editorAndPreviewFit() async throws {
        try await SOPFixture.run { model, _ in
            let (registry, access) = try session(model)
            let scope = try await access.prepare(in: model, customerID: nil)
            let preview = try scope.preview(selection)
            for scheme in [ColorScheme.light, .dark] {
                for size in [CGSize(width: 560, height: 500), CGSize(width: 788, height: 566)] {
                    let editor = MCPPlanEditor(model: model, client: access.client, registry: registry) { _ in }
                    let window = NSHostingView(rootView: editor.environment(\.colorScheme, scheme)
                        .frame(width: size.width, height: size.height))
                    window.layoutSubtreeIfNeeded()
                    #expect(window.fittingSize == size)
                    let host = NSHostingView(rootView: MCPPlanReview(preview).environment(\.colorScheme, scheme)
                        .frame(width: size.width, height: size.height))
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize == size)
                    for context in [access, nil] {
                        let pane = MCPProposalPane(home: model.files.home, access: context) {}
                        let rendered = NSHostingView(rootView: pane.environment(\.colorScheme, scheme)
                            .frame(width: size.width, height: size.height))
                        rendered.layoutSubtreeIfNeeded()
                        #expect(rendered.fittingSize == size)
                    }
                }
            }
            #expect(try registry.currentPlan(for: access.client) == nil)
        }
    }
}
