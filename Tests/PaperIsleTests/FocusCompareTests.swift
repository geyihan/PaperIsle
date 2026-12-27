import Foundation
import SwiftUI
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("专注资料对照", .serialized)
struct FocusCompareTests {
    private enum Sample {
        static let local = "本机样本", shared = "只读样本"
        static let title = "核对稿", task = "核对两份合成资料"
        static let first = "原稿摘录", second = "补充稿摘录"
        static let extra = "第三份资料", outside = "另一项任务的资料"
        static let draft = "保留未提交的专注备注", edit = "另一处编辑"
        static let body = String(repeating: "\n\n用于测试独立滚动的段落。", count: 64)
        static let startup = Duration.seconds(12), poll = Duration.milliseconds(10)
        static let remote = "compareSeries", past = remote + ".1"

        static func snapshot(advanced: Bool) -> OmniSnapshot {
            let ids = advanced ? [remote, past] : [remote]
            let records = ids.map { id in
                OmniPlanRecord(id: id, title: task, project: nil, tags: [], planned: nil, due: nil,
                               completed: id == past ? ActionFixture.now : nil, status: id == past ? .completed : .open)
            }
            let states = ids.map { ($0, OmniCatalog.CompletionState(repeating: true, past: $0 == past, modified: nil)) }
            return OmniSnapshot(items: records, catalog: .init(folders: [], projects: [], taskIDs: ids, parents: [:],
                tags: [], plannedDates: [:], displayOnly: [], completionStates: Dictionary(uniqueKeysWithValues: states)))
        }
    }

    @MainActor
    private struct Fixture {
        let model: Workspace
        let focus: FocusSessionState
        let local: Entry, shared: Entry
        let extra: EntryKey, outside: EntryKey

        func session() throws -> FocusCompareSession {
            let item = try #require(model.plans.items.first { $0.id == focus.taskID })
            let target = FocusMaterialTarget(model: model, session: focus, item: item)
            return try FocusCompareSession(model: model, target: target)
        }
    }

    private func anchor(_ entry: Entry, quote: String) throws -> Clipping {
        let page = ReadingPage(entry: entry, sourceID: nil)
        return try ClippingAnchor.capture(entry: entry, page: page, selection: (page.text as NSString).range(of: quote))
    }

    private func isolated(remote: Bool = false, _ run: (Fixture) async throws -> Void) async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        // Two libraries share a document UUID and a title, but have different text and permissions.
        let first = Document(title: Sample.title, body: Sample.first + Sample.body)
        let second = Document(id: first.id, title: first.title, body: Sample.second + Sample.body)
        let extra = Document(title: Sample.extra, body: Sample.extra)
        let outside = Document(title: Sample.outside, body: Sample.outside)
        let seed = try LibraryStore.create(at: files.myLibrary, name: Sample.local, hierarchical: true)
        let local = try LibraryStore.save(outside, in: LibraryStore.save(extra, in: LibraryStore.save(first, in: seed)))
        let root = home.appending(path: Sample.shared, directoryHint: .isDirectory)
        let shared = try LibraryStore.save(second, in: LibraryStore.create(at: root, name: Sample.shared, hierarchical: true))
        var settings = LocalState(examples: false)
        try settings.register(.init(library: shared, mode: .readOnly))
        var extensions = ExtensionPreferences()
        extensions.set(.omniFocus, enabled: remote)
        settings.extensions = extensions
        try settings.save(to: files.settings)
        let model = Workspace(files: files)
        defer {
            model.endFocusSession(reopenPlanner: false)
            model.omniRefresh.stop()
            model.markdownMonitor.synchronize([])
        }
        model.refresh()
        let deadline = ContinuousClock.now.advanced(by: Sample.startup)
        while model.inProgress || model.busySearching || model.indexStatus == .working || model.recognition.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: Sample.poll)
        }
        try #require(model.errorMessage == nil)
        let a = try #require(model.materialEntry(.init(library: local.id, document: first.id)))
        let b = try #require(model.materialEntry(.init(library: shared.id, document: second.id)))
        let third = EntryKey(library: local.id, document: extra.id)
        let unlinked = EntryKey(library: local.id, document: outside.id)
        let store = model.plans
        let item: PlanItem
        if remote {
            try store.mergeSnapshot(Sample.snapshot(advanced: false), links: [])
            let current = try #require(store.items.first)
            let links = [a, b].map { TaskMaterial(key: $0.id, anchor: nil) }
            item = try store.changeMaterials(.append(links), on: current, version: store.generation)
        } else {
            try store.save(PlanItem(title: Sample.task, key: unlinked), replacing: nil)
            var task = PlanItem(title: Sample.task, key: a.id, anchor: try anchor(a, quote: Sample.first))
            try task.appendMaterials([.init(key: b.id, anchor: try anchor(b, quote: Sample.second)),
                                      .init(key: third, anchor: nil)])
            try store.save(task, replacing: nil)
            item = task
        }
        let focus = FocusSessionState(item: item, returnFilter: .init(scope: .day))
        focus.noteDraft = Sample.draft
        focus.elapsedSeconds = FocusTimerMath.secondsPerMinute
        model.installFocus(focus)
        try await run(.init(model: model, focus: focus, local: a, shared: b, extra: third, outside: unlinked))
    }

    @Test func swapKeepsQuotesWithTheirDocumentsAndDoesNotWrite() async throws {
        try await isolated { f in
            let model = f.model, a = f.local.id, b = f.shared.id
            let plan = model.plans.reviewRevisionCheck(), links = model.taskLinks.reviewRevisionCheck()
            let before = f.focus.checkpoint(), selection = model.selected?.id
            let compare = try f.session()
            #expect(compare.choices == [a, b, f.extra])
            let pair = try await compare.preview(left: a, right: b, in: model)
            #expect(pair.left.id == a && pair.right.id == b && pair.right.mode == .readOnly)
            #expect(pair.left.doc == f.local.doc && pair.right.doc == f.shared.doc)
            #expect(pair.leftQuote == Sample.first && pair.rightQuote == Sample.second)
            let swapped = try await compare.preview(left: b, right: a, in: model)
            #expect(swapped.left.id == b && swapped.right.id == a)
            #expect(swapped.leftQuote == Sample.second && swapped.rightQuote == Sample.first)
            let supplements = try await compare.preview(left: f.extra, right: b, in: model)
            #expect(supplements.left.id == f.extra && supplements.right.id == b)
            #expect(supplements.leftQuote == nil && supplements.rightQuote == Sample.second)
            #expect(model.selected?.id == selection && model.editorTabs.isEmpty)
            #expect(model.focusSession === f.focus && !f.focus.running && f.focus.checkpoint() == before)
            try plan()
            try links()
            for entry in [f.local, f.shared] {
                #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
            }
        }
    }

    @Test func choicesRejectDuplicatesOtherTasksAndMissingDocuments() async throws {
        try await isolated { f in
            let store = f.model.plans, compare = try f.session()
            let a = f.local.id, missing = EntryKey(library: a.library, document: UUID())
            try #require(f.model.materialEntry(f.outside) != nil)
            for invalid in [a, f.outside, missing] {
                await #expect(throws: (any Error).self) { try await compare.preview(left: a, right: invalid, in: f.model) }
                await #expect(throws: (any Error).self) { try await compare.preview(left: invalid, right: a, in: f.model) }
            }
            let item = try #require(store.items.first { $0.id == f.focus.taskID })
            var changed = item
            changed.materials = [.init(key: missing, anchor: nil), .init(key: f.extra, anchor: nil)]
            try store.save(changed, replacing: item)
            #expect(try f.session().choices == [a, f.extra])
            await #expect(throws: (any Error).self) { try await compare.preview(left: a, right: f.shared.id, in: f.model) }
            var last = changed
            last.materials = [.init(key: missing, anchor: nil)]
            try store.save(last, replacing: changed)
            #expect(throws: (any Error).self) { try f.session() }
        }
    }

    @Test func unavailableHistoricalQuoteAndCancelledReadNeverReachThePreview() async throws {
        try await isolated { f in
            let model = f.model, store = model.plans
            let task = try #require(store.items.first { $0.id == f.focus.taskID })
            var historical = f.shared.doc
            historical.body = Sample.edit
            let old = Entry(library: f.shared.library, mode: f.shared.mode, doc: historical)
            var updated = task
            updated.materials = [.init(key: old.id, anchor: try anchor(old, quote: Sample.edit))]
            try store.save(updated, replacing: task)
            let compare = try f.session()
            let request = Task { @MainActor in
                try await compare.preview(left: f.local.id, right: f.shared.id, in: model)
            }
            request.cancel()
            await #expect(throws: CancellationError.self) { try await request.value }
            let pair = try await compare.preview(left: f.local.id, right: f.shared.id, in: model)
            #expect(pair.rightQuote == nil && pair.right.doc == f.shared.doc)
            #expect(pair.leftQuote == Sample.first)
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView { return [scroll] }
        return view.subviews.flatMap { scrollViews(in: $0) }
    }

    @Test func narrowWindowAndIndependentScrollPositions() async throws {
        typealias Panes = FocusComparePanes
        #expect(Panes.sideBySide(width: Panes.wideWidth))
        for width in [Panes.wideWidth.nextDown, Panes.minimumWidth, .zero, .nan, .infinity] {
            #expect(!Panes.sideBySide(width: width))
        }
        try await isolated { f in
            let pair = try await f.session().preview(left: f.local.id, right: f.shared.id, in: f.model)
            let frame = CGRect(x: .zero, y: .zero, width: Panes.wideWidth, height: Panes.minimumHeight)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            for scheme in [ColorScheme.light, .dark] {
                let panes = Panes(model: f.model, pair: pair)
                let host = NSHostingView(rootView: panes.environment(\.colorScheme, scheme))
                host.frame = frame
                window.contentView = host
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                let views = scrollViews(in: host)
                try #require(views.count == FocusComparePair.count)
                let first = try #require(views.first), second = try #require(views.last)
                for (active, idle) in [(first, second), (second, first)] {
                    let origin = active.contentView.bounds.origin, unchanged = idle.contentView.bounds.origin
                    let step = origin.y > .zero ? -MistLayout.interval : MistLayout.interval
                    let offset = CGPoint(x: origin.x, y: origin.y + step)
                    active.contentView.scroll(to: offset)
                    active.reflectScrolledClipView(active.contentView)
                    #expect(active.contentView.bounds.origin != origin)
                    #expect(idle.contentView.bounds.origin == unchanged)
                }
                window.setContentSize(.init(width: Panes.minimumWidth, height: Panes.minimumHeight))
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                #expect(host.bounds.width == Panes.minimumWidth && host.fittingSize.height.isFinite)
                window.setContentSize(frame.size)
            }
        }
    }

    enum Publication: CaseIterable, Sendable {
        case chooser, panes
    }

    @Test(arguments: Publication.allCases)
    func revokedAfterWorkerFinishesDoesNotPublish(_ stage: Publication) async throws {
        try await isolated(remote: stage == .panes) { f in
            let model = f.model, compare = try f.session()
            let settings = try LocalState.read(from: model.files.settings)
            var revoked = settings
            switch stage {
            case .chooser:
                try #require(compare.choices.count > FocusComparePair.count)
                try await compare.authorize(in: model)
                revoked.mounts.removeAll()
                revoked.baselines = nil
            case .panes:
                try #require(compare.choices.count == FocusComparePair.count)
                _ = try await compare.preview(left: f.local.id, right: f.shared.id, in: model)
                revoked.extensions?.set(.omniFocus, enabled: false)
            }
            // Do not yield between the external write and the publication.
            try revoked.save(to: model.files.settings)
            try #require(compare.current(in: model))
            var published = false
            #expect(throws: Problem.self) {
                try compare.publishIfCurrent(in: model) { published = true }
            }
            #expect(!published && !compare.current(in: model))
            try settings.save(to: model.files.settings)
            #expect(throws: Problem.self) {
                try compare.publishIfCurrent(in: model) { published = true }
            }
            #expect(!published)
            try f.session().publishIfCurrent(in: model) { published = true }
            #expect(published)
        }
    }

    enum Change: CaseIterable, Sendable {
        case mountRemoved, replacedSource, externalPlan, externalDraft, newSession, backgroundEdit
        case advancedSeries, extensionRevoked
    }

    @Test(arguments: Change.allCases)
    func previewRechecksBeforeReading(_ change: Change) async throws {
        try await isolated(remote: change == .advancedSeries || change == .extensionRevoked) { f in
            let model = f.model, compare = try f.session(), before = f.focus.checkpoint()
            let a = f.local.id, b = f.shared.id
            _ = try await compare.preview(left: a, right: b, in: model)
            defer { if let tab = model.editor(for: a) { model.releaseEditor(tab) } }
            switch change {
            case .mountRemoved, .extensionRevoked:
                var settings = try LocalState.read(from: model.files.settings)
                if change == .mountRemoved {
                    settings.mounts.removeAll()
                    settings.baselines = nil
                } else {
                    settings.extensions?.set(.omniFocus, enabled: false)
                }
                try settings.save(to: model.files.settings)
                try #require(model.materialEntry(b) != nil)
                await #expect(throws: (any Error).self) { try await compare.authorize(in: model) }
            case .replacedSource:
                var document = f.shared.doc
                document.body = Sample.edit
                _ = try LibraryStore.save(document, in: f.shared.library)
                try #require(model.materialEntry(b)?.doc == f.shared.doc)
            case .externalPlan:
                try PlanStore(home: model.files.home).save(PlanItem(title: Sample.extra), replacing: nil)
            case .externalDraft:
                let draft = try DraftRecord(id: UUID(), library: f.local.library, original: f.local.doc, existing: true,
                    folderID: nil, title: f.local.doc.title, body: Sample.edit, tags: String(), attributes: [],
                    fileNames: [], removedNames: [])
                _ = try DraftStore.load(home: model.files.home).saving(draft)
                try #require(model.drafts?.items.isEmpty == true)
            case .newSession:
                let same = try #require(model.plans.items.first { $0.id == f.focus.taskID })
                model.installFocus(FocusSessionState(item: same, returnFilter: f.focus.returnFilter))
            case .backgroundEdit:
                model.openEditor(f.local.library, f.local.doc, [], opening: .background)
                let tab = try #require(model.editor(for: a))
                tab.input.body = Sample.edit
                try #require(tab.hasEdits && model.activeEditorID == nil)
                #expect(try f.session().choices == [b, f.extra])
            case .advancedSeries:
                try model.plans.mergeSnapshot(Sample.snapshot(advanced: true), links: [])
                let current = try #require(model.plans.items.first { $0.id == f.focus.taskID })
                try #require(current.reviewIdentity != f.focus.reviewIdentity && current.documentKeys == [a, b])
                #expect(throws: (any Error).self) { try f.session() }
            }
            await #expect(throws: (any Error).self) { try await compare.preview(left: a, right: b, in: model) }
            if change == .backgroundEdit { #expect(model.editor(for: a)?.input.body == Sample.edit) }
            if change == .externalDraft { #expect(try DraftStore.load(home: model.files.home).items.first?.body == Sample.edit) }
            #expect(f.focus.checkpoint() == before && !f.focus.running)
            #expect(!model.omniWrites.busy && model.omniRefresh.reading == nil)
        }
    }
}
