import Foundation
import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("专注资料的本机关联", .timeLimit(.minutes(1)))
struct FocusMaterialTests {
    private struct Fixture {
        let model: Workspace
        let home: URL
        let primary: EntryKey
        let local: EntryKey
        let shared: EntryKey
        let external: Library
        let session: FocusSessionState

        @MainActor func target() throws -> FocusMaterialTarget {
            let item = try #require(model.plans.items.first)
            return FocusMaterialTarget(model: model, session: session, item: item)
        }

        @MainActor func settled() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while model.inProgress || model.busySearching || model.indexStatus == .working || model.recognition.busy {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(model.errorMessage == nil)
        }
    }

    private func isolated(primary: Bool = true, remote: Bool = false, remoteTitle: String? = nil,
                          _ body: (Fixture) async throws -> Void) async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        let source = Document(title: "主来源", body: "保留这一段摘录")
        let other = Document(title: "同名资料", body: "仅保存在知识库")
        let seed = try LibraryStore.create(at: files.myLibrary, name: "本机", hierarchical: true)
        let library = try LibraryStore.save(other, in: LibraryStore.save(source, in: seed))
        let root = home.appending(path: "read-only", directoryHint: .isDirectory)
        let shared = try LibraryStore.save(other, in: LibraryStore.create(at: root, name: "共享", hierarchical: true))
        var state = LocalState(examples: false)
        try state.register(.init(library: shared, mode: .readOnly))
        var prefs = ExtensionPreferences()
        prefs.set(.omniFocus, enabled: remote)
        state.extensions = prefs
        try state.save(to: files.settings)
        let entry = Entry(library: library, mode: .local, doc: source)
        let page = ReadingPage(entry: entry, sourceID: nil)
        let anchor = try ClippingAnchor.capture(entry: entry, page: page,
                                                selection: (page.text as NSString).range(of: source.body))
        let store = PlanStore(home: home)
        if remote {
            let sample = ActionFixture.item("focusTarget")
            let row = OmniPlanRecord(id: "focusTarget", title: remoteTitle ?? sample.title, project: sample.project, tags: [],
                                     planned: nil, due: nil, completed: nil, status: .open)
            try store.mergeSnapshot(.init(items: [row], catalog: ActionFixture.catalog([sample])), links: [])
        } else {
            let task = PlanItem(title: "专注测试", key: primary ? entry.id : nil, anchor: primary ? anchor : nil)
            try store.save(task, replacing: nil)
        }
        let model = Workspace(files: files)
        defer {
            model.endFocusSession(reopenPlanner: false)
            model.omniRefresh.stop()
            model.markdownMonitor.synchronize([])
        }
        model.refresh()
        let row = try #require(model.plans.items.first)
        let session = FocusSessionState(item: row, returnFilter: PlanFilter(scope: .day))
        let fixture = Fixture(model: model, home: home, primary: entry.id,
                              local: EntryKey(library: library.id, document: other.id),
                              shared: EntryKey(library: shared.id, document: other.id),
                              external: shared, session: session)
        try await fixture.settled()
        try #require(model.materialEntry(fixture.shared)?.mode == .readOnly)
        model.installFocus(session)
        try await body(fixture)
        try await fixture.settled()
    }

    @Test("子任务标题未确认时，结束、切换和退出均保留当前会话")
    func protectPendingChild() async throws {
        try await isolated { f in
            let draft = f.session.childDraft
            let id = UUID()
            try draft.begin(id)
            try draft.edit("待确认的子任务", for: id)
            f.model.endFocusSession(reopenPlanner: false)
            #expect(f.model.focusSession === f.session)
            #expect(!f.model.allowFocusSwitch(f.session))
            #expect(!f.model.stageFocusExit())
            #expect(f.session.message == FocusPolicy.childBlocked)
            _ = try draft.start(id)
            draft.clear(id)
            #expect(!f.model.stageFocusExit())
            draft.finish(id, saved: false)
            #expect(draft.title == "待确认的子任务")
            draft.clear(id)
            #expect(f.model.stageFocusExit())
        }
    }

    @Test("专注恢复保留来源限制，缺少范围证据不会获得资料权限")
    func materialScopeOnRecovery() async throws {
        try await isolated { f in
            let item = try f.target().item
            let local = FocusSessionState(item: item, returnFilter: PlanFilter(scope: .day, source: .local))
            var checkpoint = local.checkpoint()
            let session = FocusSessionState(resuming: checkpoint)
            f.model.installFocus(session)
            try FocusMaterialTarget(model: f.model, session: session, item: item).validate(f.model)
            #expect(session.returnFilter.source == .local)
            for scope: FocusReturnScope? in [nil, .source(.omniFocus)] {
                checkpoint.scope = scope
                let restored = FocusSessionState(resuming: checkpoint)
                f.model.installFocus(restored)
                let target = FocusMaterialTarget(model: f.model, session: restored, item: item)
                #expect(throws: (any Error).self) { try target.validate(f.model) }
                #expect(restored.checkpoint().scope == scope)
            }
            checkpoint.scope = .customer(.init(folderID: "branch", sources: .omni), source: .local)
            #expect(throws: (any Error).self) { try checkpoint.validate() }
        }
    }

    @Test func appendRevealRemoveAndSaveDoNotTouchSourceOrDraft() async throws {
        try await isolated { f in
            let model = f.model
            f.session.elapsedSeconds = 120
            f.session.noteDraft = "本轮尚未保存"
            let original = try f.target()
            let choice = try original.selection(in: model)
            try choice.append([.document(f.shared), .document(f.local)], in: model)
            let added = try f.target()
            #expect(added.item.documentKeys == [f.primary, f.shared, f.local])
            #expect(added.item.anchor == original.item.anchor && added.item.note.isEmpty)
            #expect(f.session.noteDraft == "本轮尚未保存" && f.session.elapsedSeconds == 120)
            #expect(PlanStore(home: f.home).items == [added.item])
            let entry = try #require(model.materialEntry(f.shared))
            try added.open(entry, in: model)
            try await f.settled()
            #expect(model.selected?.id == f.shared)
            let link = try #require(added.item.materials?.first)
            try added.remove(link, in: model)
            #expect(throws: (any Error).self) { try added.remove(link, in: model) }
            try f.session.save(to: model.plans, recordTime: true)
            let after = try f.target().item
            #expect(after.documentKeys == [f.primary, f.local] && after.anchor == original.item.anchor)
            #expect(after.actualMinutes == 2 && after.note == "本轮尚未保存")
            #expect(try LibraryStore.load(at: f.external.root).revision == f.external.revision)
            for scheme in [ColorScheme.light, .dark] {
                let rail = FocusSplitRail(model: model, session: f.session)
                let view = NSHostingView(rootView: rail.environment(\.colorScheme, scheme))
                view.layoutSubtreeIfNeeded()
                #expect(view.fittingSize.width > 0 && view.fittingSize.width <= Desktop.sheetWidth)
            }
        }
    }

    @Test func invalidBatchAndStaleSelectionNeverPartiallyUpdate() async throws {
        try await isolated { f in
            let model = f.model
            let target = try f.target()
            let selection = try target.selection(in: model)
            let local = QuickOpenTarget.document(f.local)
            let invalid: [[QuickOpenTarget]] = [[], [local, local], [local, .document(f.primary)],
                [local, .library(f.shared.library)], [local, .document(.init(library: f.local.library, document: UUID()))],
                Array(repeating: local, count: MaterialPolicy.perTask + 1)]
            for choices in invalid {
                #expect(throws: (any Error).self) { try selection.append(choices, in: model) }
            }
            let replacement = try LibraryStore.save(Document(title: "新增", body: "模拟库修订"), in: f.external)
            model.refresh()
            try await f.settled()
            #expect(model.materialEntry(f.shared)?.library.revision == replacement.revision)
            #expect(throws: (any Error).self) { try selection.append([local, .document(f.shared)], in: model) }
            let fresh = try target.selection(in: model)
            // Simulate an unmount using only this fixture's local settings.
            var withoutShared = model.local
            withoutShared.mounts.removeAll { $0.id == f.shared.library }
            withoutShared.baselines?.removeAll { $0.libraryID == f.shared.library }
            try withoutShared.save(to: WorkspaceFiles(home: f.home).settings)
            model.refresh()
            try await f.settled()
            #expect(model.materialEntry(f.shared) == nil)
            #expect(throws: (any Error).self) { try fresh.append([local, .document(f.shared)], in: model) }
            #expect(model.plans.generation == target.version && PlanStore(home: f.home).items == [target.item])
        }
    }

    @Test func detachedDocumentCanBeUnlinkedWithoutResolvingTheOriginal() async throws {
        try await isolated { f in
            let model = f.model
            try f.target().selection(in: model).append([.document(f.shared)], in: model)
            let added = try f.target()
            let link = try #require(added.item.materials?.first)
            var local = model.local
            local.mounts.removeAll { $0.id == f.shared.library }
            local.baselines?.removeAll { $0.libraryID == f.shared.library }
            try local.save(to: WorkspaceFiles(home: f.home).settings)
            model.refresh()
            try await f.settled()
            #expect(model.materialEntry(f.shared) == nil)
            try f.target().remove(link, in: model)
            let after = try f.target()
            #expect(after.item.key == f.primary && after.item.materials == nil && after.item.anchor == added.item.anchor)
            #expect(try LibraryStore.load(at: f.external.root).revision == f.external.revision)
        }
    }

    @Test func draftIsVolatileUntilSavedAndLinkRequiresANewDecision() async throws {
        try await isolated { f in
            let model = f.model
            let target = try f.target()
            f.session.noteDraft = "本轮备注，保持不变"
            let before = try #require(model.materialEntry(f.primary)?.library)
            let abandoned = try FocusOutputDraft(model: model, target: target)
            abandoned.body = "未保存的内容"
            #expect(try LibraryStore.load(at: before.root).revision == before.revision)
            #expect(abandoned.saved == nil && !abandoned.committed)
            await #expect(throws: (any Error).self) { try await abandoned.link(in: model) }

            let draft = try FocusOutputDraft(model: model, target: target)
            #expect(draft.body == f.session.noteDraft)
            #expect(draft.destination(in: model)?.root == before.root)
            draft.title = String(repeating: "x", count: Policy.maxName + 1)
            await #expect(throws: (any Error).self) { try await draft.save(in: model) }
            draft.title = "成果"
            draft.body = "  "
            await #expect(throws: (any Error).self) { try await draft.save(in: model) }
            #expect(try LibraryStore.load(at: before.root).revision == before.revision)
            draft.body = "已经整理的成果"
            try await draft.save(in: model)
            let saved = try #require(draft.saved)
            #expect(draft.committed && !draft.linked && saved.body == draft.body)
            #expect(draft.destination(in: model) == nil)
            #expect(model.plans.generation == target.version && model.plans.items == [target.item])
            await #expect(throws: (any Error).self) { try await draft.save(in: model) }
            try await f.settled()
            let stored = try LibraryStore.load(at: before.root)
            #expect(stored.documents.count == before.documents.count + 1)
            #expect(stored.documents.contains(where: { $0.id == saved.id }))
            model.panel = .planner(nil)
            await #expect(throws: (any Error).self) { try await draft.link(in: model) }
            model.panel = nil
            try model.plans.save(PlanItem(title: "独立计划改动"), replacing: nil)
            try await draft.link(in: model)
            #expect(draft.linked)
            await #expect(throws: (any Error).self) { try await draft.link(in: model) }
            let item = try #require(model.plans.items.first { $0.id == target.item.id })
            #expect(item.key == f.primary && item.anchor == target.item.anchor)
            #expect(item.materials?.first?.key == EntryKey(library: before.id, document: saved.id))
            #expect(f.session.noteDraft == "本轮备注，保持不变" && item.note.isEmpty)
        }
    }

    enum OutputRevocation: CaseIterable, Sendable {
        case beforeSave, beforeLink
    }

    @Test(arguments: OutputRevocation.allCases)
    func outputHonorsExternalRevocationWithoutRewritingSettings(_ stage: OutputRevocation) async throws {
        try await isolated(remote: true) { f in
            let model = f.model, target = try f.target()
            let library = try #require(model.materialEntry(f.primary)?.library)
            let last = model.local.last
            f.session.noteDraft = target.item.title
            let draft = try FocusOutputDraft(model: model, target: target)
            if stage == .beforeLink {
                try await draft.save(in: model)
                try await f.settled()
                try #require(draft.committed && draft.saved != nil)
                #expect(model.local.last == last)
            }
            var settings = try LocalState.read(from: model.files.settings)
            settings.extensions?.set(.omniFocus, enabled: false)
            try settings.save(to: model.files.settings)
            try #require(model.companionEnabled)
            switch stage {
            case .beforeSave:
                await #expect(throws: (any Error).self) { try await draft.save(in: model) }
                #expect(!draft.committed && draft.saved == nil)
                #expect(try LibraryStore.load(at: library.root).revision == library.revision)
            case .beforeLink:
                await #expect(throws: (any Error).self) { try await draft.link(in: model) }
                let saved = try #require(draft.saved)
                #expect(try LibraryStore.load(at: library.root).documents.contains(saved))
            }
            let disk = try LocalState.read(from: model.files.settings)
            #expect(disk.extensions?.enabled.contains(.omniFocus) == false)
            #expect(!draft.saving && !draft.linking && !draft.linked)
            #expect(model.plans.generation == target.version && model.plans.items == [target.item])
            #expect(PlanStore(home: f.home).items == [target.item] && model.taskLinks.items.isEmpty)
        }
    }

    @Test func outputLinkCanRetryAfterConcurrentSettingsWrite() async throws {
        try await isolated(remote: true) { f in
            let model = f.model, target = try f.target()
            f.session.noteDraft = target.item.title
            let draft = try FocusOutputDraft(model: model, target: target)
            try await draft.save(in: model)
            try await f.settled()
            let saved = try #require(draft.saved)
            let library = try #require(model.materialEntry(f.primary)?.library)
            do {
                let lease = try SettingsWriteLease.acquire(home: f.home)
                defer { withExtendedLifetime(lease) {} }
                await #expect(throws: Problem.self) { try await draft.link(in: model) }
                #expect(draft.committed && !draft.linked && !draft.linking)
                try model.plans.checkRevision(target.version)
            }
            try await draft.link(in: model)
            let key = EntryKey(library: library.id, document: saved.id)
            #expect(draft.linked && model.plans.items.first?.documentKeys == [key])
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
        }
    }

    @Test func finalAccessCheckRejectsMaterialCommitWithoutChangingThePlan() async throws {
        try await isolated(remote: true) { f in
            let model = f.model, target = try f.target()
            let access = MaterialReviewStamp(model, customer: nil)
            try access.checkAccess(model.files)
            var settings = try LocalState.read(from: model.files.settings)
            settings.extensions?.set(.omniFocus, enabled: false)
            try settings.save(to: model.files.settings)
            var checked = false
            #expect(throws: Problem.self) {
                _ = try model.plans.setMaterial(.init(key: f.local, anchor: nil), on: target.item,
                                                linked: true, version: target.version) {
                    checked = true
                    try access.checkAccess(model.files)
                }
            }
            #expect(checked)
            try model.plans.checkRevision(target.version)
            #expect(model.plans.items == [target.item] && PlanStore(home: f.home).items == [target.item])
        }
    }

    @Test func focusOutputSheetAndCancelledActionsCannotImplicitlyLink() async throws {
        try await isolated(remote: true) { f in
            let model = f.model
            let target = try f.target()
            f.session.noteDraft = "待确认的本机笔记"
            let draft = try FocusOutputDraft(model: model, target: target)
            let before = try #require(model.materialEntry(f.primary)?.library)
            let cancelled = Task { @MainActor in try await draft.save(in: model) }
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            #expect(!draft.committed && !draft.saving)
            #expect(try LibraryStore.load(at: before.root).revision == before.revision)
            for committed in [false, true] {
                if committed {
                    try await draft.save(in: model)
                    try await f.settled()
                }
                for scheme in [ColorScheme.light, .dark] {
                    let sheet = FocusOutputSheet(model: model, draft: draft)
                    let view = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme))
                    view.layoutSubtreeIfNeeded()
                    #expect(view.fittingSize.width == Desktop.sheetWidth)
                    #expect(view.fittingSize.height == PlannerLayout.editorHeight)
                    #expect(draft.committed == committed && !draft.linked)
                }
            }
            let cancelledLink = Task { @MainActor in try await draft.link(in: model) }
            cancelledLink.cancel()
            await #expect(throws: CancellationError.self) { try await cancelledLink.value }
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            await #expect(throws: (any Error).self) { try await draft.link(in: model) }
            #expect(!draft.linked && !draft.linking && draft.saved != nil)
            #expect(model.plans.items == [target.item] && model.taskLinks.items.isEmpty)
            #expect(try LibraryStore.load(at: before.root).documents.count == before.documents.count + 1)
        }
    }

    @Test func shortcutAndCompanionResolveAfterLocalOutputWithoutTransferringText() async throws {
        try await isolated(remote: true) { f in
            let model = f.model
            let target = try f.target()
            f.session.noteDraft = "不进入链接或预览的专注产出"
            let draft = try FocusOutputDraft(model: model, target: target)
            draft.title = "不进入宿主的笔记标题"
            try await draft.save(in: model)
            try await f.settled()
            try await draft.link(in: model)
            let current = try f.target()
            let key = try #require(current.item.materials?.first?.key)
            #expect(model.materialEntry(key)?.doc.body == f.session.noteDraft)
            var addresses = [String]()
            try await OmniShortcut.copy(item: current.item, version: current.version, store: model.plans,
                                        authorized: { model.companionEnabled }) {
                addresses.append($0)
                return true
            }
            let remote = try #require(current.item.remoteID)
            #expect(addresses == [OmniCompanionRoute.prefix + remote])
            let text = try #require(addresses.first)
            let link = try #require(URL(string: text))
            let route = try #require(OmniCompanionRoute(link))
            model.inspectCompanion(route)
            #expect(model.panel == nil && model.focusSession === f.session)
            model.endFocusSession(reopenPlanner: false)
            model.inspectCompanion(route)
            guard case .companion(let request) = model.panel else { Issue.record("未定位到当前任务"); return }
            let result = try await request.localPreview(store: model.plans, enabled: model.companionEnabled)
            #expect(result.task == target.item.id && result.title == target.item.title)
            #expect(!String(describing: result).contains(draft.body))
            #expect(!String(describing: result).contains(draft.title))
            #expect(model.plans.generation == current.version && model.taskLinks.items.isEmpty)
            #expect(!model.omniWrites.busy && model.omniRefresh.reading == nil)
            model.panel = nil
        }
    }

    @Test func unsignalledDiskEditRejectsTheOldReceipt() async throws {
        try await isolated { f in
            let model = f.model
            let target = try f.target()
            f.session.noteDraft = "只关联已确认的这一份"
            let draft = try FocusOutputDraft(model: model, target: target)
            try await draft.save(in: model)
            try await f.settled()
            var changed = try #require(draft.saved)
            let library = try #require(model.materialEntry(f.primary)?.library)
            changed.body = "另一个写入者修改了笔记"
            let updated = try LibraryStore.save(changed, in: library)
            await #expect(throws: (any Error).self) { try await draft.link(in: model) }
            #expect(model.plans.items == [target.item] && !draft.linked && !draft.linking)
            #expect(try LibraryStore.load(at: library.root).revision == updated.revision)
        }
    }

    @Test func switchingSessionsNeverRedirectsSavedOrUncommittedOutputs() async throws {
        try await isolated { f in
            let model = f.model
            f.session.noteDraft = "输出内容"
            let target = try f.target()
            let draft = try FocusOutputDraft(model: model, target: target)
            let notSaved = try FocusOutputDraft(model: model, target: target)
            try await draft.save(in: model)
            try await f.settled()
            let saved = try #require(draft.saved)
            let library = try #require(model.materialEntry(f.primary)?.library)
            model.installFocus(FocusSessionState(item: target.item, returnFilter: f.session.returnFilter))
            await #expect(throws: (any Error).self) { try await draft.link(in: model) }
            await #expect(throws: (any Error).self) { try await notSaved.save(in: model) }
            #expect(model.plans.generation == target.version && model.plans.items == [target.item])
            #expect(try LibraryStore.load(at: library.root).documents.contains { $0.id == saved.id })
            #expect(!notSaved.committed && !draft.linked)
        }
    }

    @Test func oldSessionTaskRevisionAndExternalWriteAreRejected() async throws {
        try await isolated { f in
            let model = f.model
            let original = try f.target()
            let choice = try original.selection(in: model)
            let second = FocusSessionState(item: original.item, returnFilter: f.session.returnFilter)
            model.installFocus(second)
            #expect(throws: (any Error).self) { try choice.append([.document(f.local)], in: model) }
            model.installFocus(f.session)
            var updated = original.item
            updated.note = "其他更新"
            try model.plans.save(updated, replacing: original.item)
            #expect(throws: (any Error).self) { try choice.append([.document(f.local)], in: model) }
            let fresh = try f.target().selection(in: model)
            let external = PlanStore(home: f.home)
            try external.save(PlanItem(title: "并发写入"), replacing: nil)
            #expect(throws: (any Error).self) { try fresh.append([.document(f.local)], in: model) }
            #expect(PlanStore(home: f.home).items == external.items && model.plans.items == [updated])
        }
    }

    @Test func currentDocumentRetainsPrimaryAndRemoteLinksAreLocalOnly() async throws {
        try await isolated(primary: false) { f in
            f.model.navigate(f.primary)
            try await f.settled()
            let entry = try #require(f.model.selected)
            try f.target().attachCurrent(entry, in: f.model)
            #expect(try f.target().item.key == f.primary)
            f.model.navigate(f.shared)
            try await f.settled()
            let next = try #require(f.model.selected)
            try f.target().attachCurrent(next, in: f.model)
            #expect(try f.target().item.documentKeys == [f.primary, f.shared])
            #expect(throws: (any Error).self) { try f.target().attachCurrent(next, in: f.model) }
        }
        try await isolated(remote: true) { f in
            let model = f.model
            let target = try f.target()
            let stale = try target.selection(in: model)
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            #expect(throws: (any Error).self) { try stale.append([.document(f.shared)], in: model) }
            try f.target().selection(in: model).append([.document(f.shared)], in: model)
            let linked = try f.target()
            #expect(linked.item.key == nil && linked.item.documentKeys == [f.shared])
            #expect(model.taskLinks.items.isEmpty && model.omniRefresh.reading == nil && !model.omniWrites.busy)
            var prefs = model.plans.preferences
            prefs.workScope = .init(excludedProjects: [ActionFixture.facet.id])
            try model.plans.configure(prefs)
            #expect(throws: (any Error).self) { try f.target().selection(in: model) }
        }
    }
}

extension FocusMaterialTests {
    @Test func companionRejectsIndependentlyRemovedPrimarySource() async throws {
        try await isolated(primary: false, remote: true) { f in
            let model = f.model
            model.endFocusSession(reopenPlanner: false)
            let item = try #require(model.plans.items.first)
            let primary = try #require(model.materialEntry(f.primary))
            _ = try model.plans.attachDocument(item, to: primary, version: model.plans.generation)
            let id = try #require(item.remoteID)
            model.inspectCompanion(try #require(OmniCompanionRoute(taskID: id)))
            guard case .companion(let request) = model.panel else {
                Issue.record("应进入任务预览")
                return
            }
            let permit = model.omniRefresh.permit
            let page = try await request.localSelection(store: model.plans, enabled: true)
            let row = try #require(page.rows.first)
            #expect(try request.checkedItem(row, in: model, permit: permit).key == f.primary)
            let other = TaskLinkStore(home: f.home)
            let link = try #require(other.items.first)
            try other.remove(id: link.id)
            try model.plans.checkRevision(request.version)
            #expect(throws: Problem.self) { try request.reveal(primary, row: row, in: model, permit: permit) }
            await #expect(throws: Problem.self) { try await request.localSelection(store: model.plans, enabled: true) }
            // Re-reading the link file alone must not authorize the old projection.
            model.taskLinks.reload()
            try model.taskLinks.checkRevision()
            #expect(throws: Problem.self) { try request.checkedItem(row, in: model, permit: permit) }
            await #expect(throws: Problem.self) { try await request.localSelection(store: model.plans, enabled: true) }
            model.plans.reload()
            #expect(!request.current(in: model, permit: permit))
        }
    }

    @Test func companionRechecksMaterialMembershipAndPermitBeforeNavigation() async throws {
        try await isolated(primary: false, remote: true) { f in
            let model = f.model
            try f.target().selection(in: model).append([.document(f.shared)], in: model)
            model.endFocusSession(reopenPlanner: false)
            let route = try #require(OmniCompanionRoute(projectID: ActionFixture.facet.id))
            model.inspectCompanion(route)
            guard case .companion(let request) = model.panel else {
                Issue.record("应进入项目预览")
                return
            }
            let session = model.omniRefresh.permit
            let page = try await request.localSelection(store: model.plans, enabled: model.companionEnabled)
            let row = try #require(page.rows.first)
            let shared = try #require(model.materialEntry(f.shared))
            let other = try #require(model.materialEntry(f.local))
            let before = model.plans.generation
            let revoked = OmniAutomation.Permit()
            revoked.invalidate()
            #expect(throws: Problem.self) { try request.reveal(shared, row: row, in: model, permit: revoked) }
            #expect(throws: Problem.self) { try request.reveal(other, row: row, in: model, permit: session) }
            #expect(throws: Problem.self) { try request.reveal(shared, row: nil, in: model, permit: session) }
            try request.reveal(shared, row: row, in: model, permit: session)
            try await f.settled()
            #expect(model.selected?.id == f.shared && model.plans.generation == before)
            #expect(!request.current(in: model, permit: session))
        }
    }
}

extension FocusMaterialTests {
    @Test func materialReviewRecommendationRequiresConfirmationAndStaysLocal() async throws {
        try await isolated(remote: true, remoteTitle: "本机知识整理") { f in
            let task = try #require(f.model.plans.items.first)
            let stamp = MaterialReviewStamp(f.model, customer: nil)
            let session = try #require(try await MaterialReviewSession.load(f.model, stamp: stamp))
            let encoder: @Sendable () -> SemanticEncoder = {
                SemanticEncoder(detect: { _ in .simplifiedChinese }, load: { _ in
                    .init(revision: 1, dimension: 2) { _ in [1.0, 0.1] }
                })
            }
            let results = try await session.suggestions(for: MaterialReviewIndex.owner(task),
                library: f.shared.library, in: f.model, makeEncoder: encoder)
            #expect(results.results.hits.map(\.id) == [f.shared])
            #expect(f.model.plans.items == [task])
            #expect(throws: Problem.self) { try results.entry(f.local) }
            try await session.attach(f.shared, from: results, in: f.model)
            #expect(f.model.plans.items.first?.materials?.map(\.key) == [f.shared])
            #expect(f.model.plans.items.first?.remoteID == task.remoteID)
            #expect(f.model.taskLinks.items.isEmpty)
            #expect(throws: Problem.self) { try session.check(f.model) }
        }
    }
}

extension FocusMaterialTests {
    @Test func materialReviewRoundTripAndDuplicateGuard() async throws {
        try await isolated { f in
            let model = f.model
            model.endFocusSession(reopenPlanner: false)
            let original = try #require(model.plans.items.first)
            let entry = try #require(model.materialEntry(f.primary))
            let link = MaterialReviewIndex.Link(owner: MaterialReviewIndex.owner(original), role: .primary, key: f.primary)
            var old = entry.doc
            old.body = "已替换"
            let prior = Entry(library: entry.library, mode: .local, doc: old)
            let journal = try MaterialReviewJournal(home: f.home)
            try journal.publish(journal.prepare(.confirm(link, prior, keepText: true)), home: f.home)
            @MainActor func load() async throws -> MaterialReviewSession {
                let stamp = MaterialReviewStamp(model, customer: nil)
                return try #require(try await MaterialReviewSession.load(model, stamp: stamp))
            }
            let first = try await load()
            let query = MaterialReviewUI.Query(session: first.id, tab: .updates, text: original.title, limit: 10)
            let options = try first.options(query)
            #expect(options.count == 1)
            let option = try #require(options.first)
            for scheme in [ColorScheme.light, .dark] {
                let sheet = MaterialReviewSheet(model: model, customer: nil)
                let view = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme))
                view.setFrameSize(CGSize(width: MaterialReviewUI.narrow, height: MaterialReviewUI.short))
                view.layoutSubtreeIfNeeded()
                let detail = MaterialReviewDetail(model: model, session: first, option: option, perform: { _, _ in })
                let panel = NSHostingView(rootView: detail.environment(\.colorScheme, scheme))
                panel.layoutSubtreeIfNeeded()
                #expect(panel.fittingSize.width.isFinite && view.fittingSize.height.isFinite)
            }
            let preview = try first.page.reviewTask(for: link)
            #expect(preview.origin == .local && preview.planned == nil && preview.key == f.primary)
            try await first.createTask(for: link, in: model)
            let second = try await load()
            #expect(second.page.changed.count == 1)
            await #expect(throws: Problem.self) { try await second.createTask(for: link, in: model) }
            #expect(model.plans.items == [preview, original])
            try await second.save(.confirm(link, keepText: false), in: model)
            #expect(throws: Problem.self) { try second.check(model) }
            let final = try await load()
            #expect(final.page.changed.isEmpty)
            #expect(final.page.rows.allSatisfy { $0.baseline?.text == nil })
            try await final.save(.stop(link), in: model)
            #expect(try MaterialReviewJournal(home: f.home).count == 0)
            #expect(PlanStore(home: f.home).items.map(\.id) == [preview.id, original.id])
        }
    }

    @Test func materialReviewRejectsReplacementOnDisk() async throws {
        try await isolated { f in
            let entry = try #require(f.model.materialEntry(f.primary))
            let stamp = MaterialReviewStamp(f.model, customer: nil)
            let session = try #require(try await MaterialReviewSession.load(f.model, stamp: stamp))
            let link = try #require(session.page.rows.first?.id)
            var edited = entry.doc
            edited.body = "窗口外二次修改"
            _ = try LibraryStore.save(edited, in: entry.library)
            await #expect(throws: Problem.self) { try await session.save(.confirm(link, keepText: true), in: f.model) }
            #expect(try MaterialReviewJournal(home: f.home).count == 0)
        }
    }
}

extension FocusMaterialTests {
    @Test func materialReviewPermissionChangesAndLocalOnlyClear() async throws {
        try await isolated { f in
            let model = f.model
            let stamp = MaterialReviewStamp(model, customer: nil)
            let initial = try #require(try await MaterialReviewSession.load(model, stamp: stamp))
            let record = try #require(initial.page.rows.first)
            try await initial.save(.confirm(record.id, keepText: true), in: model)
            let current = try #require(try await MaterialReviewSession.load(model, stamp: stamp))
            let mount = try #require(model.local.mounts.first(where: { $0.id == f.shared.library }))
            try model.toggleWrite(mount)
            await #expect(throws: Problem.self) { try await current.save(.clear, in: model) }
            #expect(try MaterialReviewJournal(home: f.home).count == 1)
            let next = MaterialReviewStamp(model, customer: nil)
            let refreshed = try #require(try await MaterialReviewSession.load(model, stamp: next))
            let invalid = MaterialReviewUI.Query(session: refreshed.id, tab: .all,
                text: String(repeating: "字", count: Policy.maxQuery + 1), limit: MaterialReviewUI.maxRows)
            #expect(throws: Problem.self) { try refreshed.options(invalid) }
            try await refreshed.save(.clear, in: model)
            #expect(try MaterialReviewJournal(home: f.home).count == 0)
            #expect(model.plans.items.first?.key == f.primary)
        }
    }

    @Test func materialReviewPermitRevocationStopsLocalReceipt() async throws {
        try await isolated(remote: true) { f in
            let stamp = MaterialReviewStamp(f.model, customer: nil)
            let session = try #require(try await MaterialReviewSession.load(f.model, stamp: stamp))
            #expect(stamp.enabled)
            session.permit.invalidate()
            #expect(throws: Problem.self) { try session.check(f.model) }
        }
    }
}

extension FocusMaterialTests {
    @Test func materialReviewAnotherProcessRevokesAccess() async throws {
        try await isolated { f in
            let model = f.model
            let stamp = MaterialReviewStamp(model, customer: nil)
            let review = try #require(try await MaterialReviewSession.load(model, stamp: stamp))
            let link = try #require(review.page.rows.first?.id)
            var settings = try LocalState.read(from: model.files.settings)
            settings.appearance = .firstRun
            try settings.save(to: model.files.settings)
            try review.check(model)
            settings.mounts.removeAll()
            settings.baselines = nil
            try settings.save(to: model.files.settings)
            #expect(throws: Problem.self) { try review.check(model) }
            await #expect(throws: Problem.self) { try await review.save(.confirm(link, keepText: true), in: model) }
            #expect(try MaterialReviewJournal(home: f.home).count == 0)
        }
    }

    @Test func materialReviewRejectsResultsFromAnotherWindowAndExternalDisable() async throws {
        try await isolated(remote: true, remoteTitle: "同名资料") { f in
            let model = f.model
            let stamp = MaterialReviewStamp(model, customer: nil)
            let review = try #require(try await MaterialReviewSession.load(model, stamp: stamp))
            let item = try #require(review.page.index.tasks.first)
            let result = try await review.suggestions(for: MaterialReviewIndex.owner(item), library: f.shared.library,
                in: model, makeEncoder: { .init(detect: { _ in .simplifiedChinese }, load: { _ in nil }) })
            _ = try result.entry(f.shared)
            let other = try #require(try await MaterialReviewSession.load(model, stamp: stamp))
            await #expect(throws: Problem.self) { try await other.attach(f.shared, from: result, in: model) }
            var settings = try LocalState.read(from: model.files.settings)
            settings.extensions?.set(.omniFocus, enabled: false)
            try settings.save(to: model.files.settings)
            await #expect(throws: Problem.self) { try await review.attach(f.shared, from: result, in: model) }
            #expect(model.plans.items == [item])
        }
    }
}

extension FocusMaterialTests {
    @Test func focusDestinationsDoNotTransferDraftOrTimerOnPresentation() async throws {
        try await isolated { f in
            let target = try f.target()
            let plans = f.model.plans, generation = plans.generation
            f.session.noteDraft = "任务备注与随手记相互独立"
            let before = f.session.checkpoint()
            for scheme in [ColorScheme.light, .dark] {
                let rail = NSHostingView(rootView: FocusSplitRail(model: f.model, session: f.session)
                    .environment(\.colorScheme, scheme).frame(height: MeetingUI.height))
                let send = NSHostingView(rootView: FocusSendSheet(model: f.model, target: target, text: "仅增量正文")
                    .environment(\.colorScheme, scheme))
                #expect(rail.fittingSize.width > .zero && send.fittingSize.height.isFinite)
            }
            #expect(f.session.checkpoint() == before)
            #expect(plans.generation == generation && plans.items.first == target.item)
            #expect(f.model.panel == nil && !f.model.omniWrites.busy)
        }
    }
}
