import Combine
import Foundation
import IsleCore
import OSLog

/// Opening checks local grants and the recovery marker without calling the host.
/// Every handoff is initiated by a distinct user action for one preview ID.
@MainActor
final class SOPSession: ObservableObject {
    struct Review: Identifiable {
        let id = UUID()
        let preview: SOPPreview
        let run: SOPRun?
        let nodes: [SOPOutline.Node]
        var comparison: (project: String, difference: SOPDifference)?
        var next: SOPOutline.Node? {
            guard let run, nodes.indices.contains(run.confirmed.count) else { return nil }
            return nodes[run.confirmed.count]
        }
    }

    enum Action {
        case choose(Entry)
        case compare(UUID, String)
        case adopt(UUID, String, Int, String)
        case begin(UUID, [String], Set<Int>)
        case resume
        case submit(UUID)
        case match(UUID, String)
        case finish(UUID)
    }

    enum Message {
        static let failed = "未能完成核对。已保留本机进度，请重新检查来源、计划和授权。"
        static let unresolved = "上次创建结果尚未核实。请先在计划中心手动同步，再核对原任务，勿重复创建。"
        static let mismatch = "无法确认这条任务。请核对同步状态、项目、上级、任务链接和来源内容。未再次提交。"
        static let rejected = "OmniFocus 未创建此项。请先刷新计划，核对项目和上级后再继续。"
        static let revoked = "知识库挂载或 OmniFocus 授权已变化。请刷新后重新打开，已保留本机进度。"
    }

    let model: Workspace
    let lockedProject: String?
    private let lockedSource: SOPSource?
    private let journal: SOPJournal
    private let customer: OmniCustomerScope?
    private let writer: OmniTaskWriter
    private let reader: OmniPlanReader
    private var job: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    @Published private(set) var accessLost = false

    @Published private(set) var snapshot: SOPJournal.Snapshot?
    @Published private(set) var review: Review?
    @Published private(set) var busy = false
    @Published private(set) var problem: String?

    init(model: Workspace, customer: OmniCustomerScope?, writer: OmniTaskWriter, reader: OmniPlanReader,
         preview: SOPPreview? = nil, lockedProject: String? = nil) {
        self.lockedProject = lockedProject
        self.lockedSource = lockedProject == nil ? nil : preview?.source
        self.model = model
        self.customer = customer
        self.journal = SOPJournal(home: model.files.home)
        self.writer = writer
        self.reader = reader
        if let preview {
            self.review = Review(preview: preview, run: nil, nodes: preview.outline.nodes)
        }
    }

    deinit { observer?.cancel() }

    private func scoped(_ value: SOPJournal.Snapshot) throws -> SOPJournal.Snapshot {
        if let lockedProject {
            guard let lockedSource, SOPRun.validID(lockedProject) else { throw SOPJournal.Policy.stale }
            if let run = value.run {
                guard run.key == lockedSource.key, run.project == lockedProject else { throw SOPJournal.Policy.unresolved }
            }
        }
        return value
    }

    func open() {
        guard !busy, observer == nil else { return }
        let access = SOPAccess(model, customer: customer)
        do { try access.check() }
        catch {
            snapshot = nil
            invalidateAccess()
            return
        }
        do {
            snapshot = try scoped(journal.read())
            if snapshot?.run != nil { review = nil }
            problem = nil
            accessLost = false
            observer = Task { @MainActor [weak self] in
                do { try await access.monitor() }
                catch { if !Task.isCancelled { self?.invalidateAccess() } }
            }
        } catch {
            snapshot = nil
            review = nil
            problem = SOPJournal.Policy.unavailable.message
        }
    }

    private func invalidateAccess() {
        accessLost = true
        review = nil
        problem = Message.revoked
        // Keep a sent operation's receipt even if its sheet is no longer valid.
        job?.cancel()
        PlanArchivePolicy.log.warning("SOP sheet invalidated by local access change")
    }

    func visible(_ review: Review) -> Bool {
        guard self.review?.id == review.id, review.preview.version == model.plans.generation, !busy else { return false }
        do {
            try SOPPreview.checkAccess(model, permit: review.preview.permit)
            try review.preview.source.check(model)
            return true
        } catch { return false }
    }

    // A scoped sheet must verify the original run first. The unfiltered
    // local entry can retire a stale, unreserved run after the source moved.
    var mayFinish: Bool { (customer == nil && lockedProject == nil) || review?.run != nil }

    func monitorComparison(_ id: UUID) async {
        guard let current = review, current.id == id, current.comparison != nil else { return }
        do { try await model.plans.monitorRevision(current.preview.version) }
        catch {
            guard !Task.isCancelled, review?.id == id else { return }
            review = nil
            problem = SOPJournal.Policy.stale.message
        }
    }

    func cancel() {
        observer?.cancel()
        observer = nil
        job?.cancel()
    }

    @discardableResult
    func start(_ action: Action) -> Task<Void, Never>? {
        guard !busy, let snapshot else { return nil }
        busy = true
        problem = nil
        let current = review
        review = nil
        let work = Task { @MainActor in
            defer {
                self.job = nil
                self.busy = false
            }
            do {
                try Task.checkCancellation()
                guard !accessLost else { throw ExtensionPreferences.unavailable }
                try SOPPreview.checkAccess(model, permit: model.omniRefresh.permit)
                try SOPAccess(model, customer: customer).check()
                try journal.checkCurrent(snapshot)
                let result = try await perform(action, snapshot: snapshot, current: current)
                try Task.checkCancellation()
                try journal.checkCurrent(result.0)
                self.snapshot = try scoped(result.0)
                self.review = result.1
            } catch {
                // A cancelled or rejected request may already have a durable
                // reservation. Never re-use the snapshot from before dispatch.
                self.snapshot = try? scoped(journal.read())
                self.review = nil
                if accessLost {
                    problem = Message.revoked
                } else if self.snapshot == nil {
                    problem = SOPJournal.Policy.unavailable.message
                } else if case .match = action {
                    problem = Message.mismatch
                } else if self.snapshot?.run?.pending != nil {
                    problem = Message.unresolved
                } else if let invalid = error as? SOPFieldIssue {
                    problem = invalid.message
                } else if error is TaskNotCreated {
                    problem = Message.rejected
                } else {
                    let known = [SOPPreview.noProjects, SOPPreview.sourceChanged, SOPPreview.selection,
                                 SOPOutline.Policy.empty, SOPOutline.Policy.full, SOPOutline.Policy.invalid,
                                 SOPJournal.Policy.stale, SOPJournal.Policy.unchanged, SOPJournal.Policy.ambiguous,
                                 SOPJournal.Policy.full, PlanArchivePolicy.full, PlanWorkScope.unavailable]
                    problem = known.first { $0.message == (error as? Problem)?.message }?.message ?? Message.failed
                }
                PlanArchivePolicy.log.warning("SOP sheet stopped and reloaded local progress")
            }
        }
        job = work
        return work
    }

    private func perform(_ action: Action, snapshot: SOPJournal.Snapshot,
                         current: Review?) async throws -> (SOPJournal.Snapshot, Review?) {
        let stale = SOPJournal.Policy.stale
        func presented(_ id: UUID) throws -> SOPPreview {
            guard let current, current.id == id, current.run == snapshot.run,
                  current.preview.customer == customer else { throw stale }
            try current.preview.check(model)
            return current.preview
        }
        if let lockedProject {
            guard let lockedSource,
                  !ProjectTemplateNote.conflicts(lockedSource.key, project: lockedProject, items: model.plans.items),
                  !model.plans.projectDocuments.contains(where: {
                $0.key != lockedProject && $0.value.contains(lockedSource.key)
            }) else { throw stale }
            try lockedSource.check(model)
            switch action {
            case .choose: throw stale
            case .compare(_, let project), .adopt(_, let project, _, _):
                guard project == lockedProject else { throw stale }
            case .begin(_, let ids, _):
                guard ids == [lockedProject] else { throw stale }
            default:
                guard snapshot.run?.project == lockedProject, snapshot.run?.key == lockedSource.key else { throw stale }
            }
        }
        let next: SOPJournal.Snapshot
        switch action {
        case .choose(let entry):
            guard snapshot.run == nil else { throw stale }
            let preview = try await SOPPreview.prepare(entry, in: model, customer: customer)
            return (snapshot, Review(preview: preview, run: nil, nodes: preview.outline.nodes))
        case let .compare(id, project):
            let preview = try presented(id)
            guard snapshot.run == nil, preview.projects.labels[project] != nil,
                  let catalog = model.plans.catalog else { throw stale }
            try await preview.recheck(model)
            let binding = snapshot.binding(preview.source.key, project)
            let items = model.plans.items
            let job = Task.detached(priority: .userInitiated) {
                try SOPDifference(preview: preview, project: project, binding: binding, items: items, catalog: catalog)
            }
            let difference = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                    onCancel: { job.cancel() })
            try await preview.recheck(model)
            return (snapshot, Review(preview: preview, run: nil, nodes: preview.outline.nodes,
                                     comparison: (project, difference)))
        case let .adopt(id, project, position, link):
            let preview = try presented(id)
            guard current?.comparison?.project == project,
                  current?.comparison?.difference.rows.contains(where: {
                      $0.position == position && $0.status == .added
                  }) == true else { throw stale }
            let updated = try await journal.adopt(snapshot, preview: preview, project: project, position: position,
                                                  link: link, model: model)
            return (updated, Review(preview: preview, run: nil, nodes: preview.outline.nodes))
        case let .begin(id, projects, selection):
            let preview = try presented(id)
            guard snapshot.run == nil, projects.count == TaskFacetSelection.projectLimit,
                  let project = projects.first else { throw stale }
            try await preview.recheck(model)
            next = try journal.begin(snapshot, preview: preview, project: project, selection: selection, model: model)
        case .resume:
            next = snapshot
        case .submit(let id):
            let preview = try presented(id)
            next = try await SOPDispatch.submit(snapshot, preview: preview, model: model, writer: writer, reader: reader)
        case let .match(id, link):
            let preview = try presented(id)
            next = try await journal.reconcile(snapshot, link: link, preview: preview, model: model)
        case .finish(let id):
            guard snapshot.run?.id == id, snapshot.run?.pending == nil else { throw stale }
            if customer != nil || lockedProject != nil {
                guard let current, current.run?.id == id else { throw stale }
                let preview = try presented(current.id)
                try await preview.recheck(model)
            }
            try Task.checkCancellation()
            let archiveLegacy = customer == nil && lockedProject == nil && current == nil
            return (try journal.close(snapshot, preview: current?.preview, archiveLegacy: archiveLegacy), nil)
        }
        try Task.checkCancellation()
        guard let run = next.run, let entry = model.materialEntry(run.key) else { throw stale }
        let fresh = try await SOPPreview.prepare(entry, in: model, customer: customer, inspecting: true)
        try SOPDispatch.inspect(run, preview: fresh, model: model)
        return (next, Review(preview: fresh, run: run, nodes: try run.nodes(in: fresh)))
    }
}
