import Combine
import Foundation
import IsleCore
import OSLog

/// Owns exactly one sheet. Opening a sheet reads only its recovery marker.
/// Every handoff is initiated by a distinct user action for one preview ID.
@MainActor
final class SOPSession: ObservableObject {
    struct Review: Identifiable {
        let id = UUID()
        let preview: SOPPreview
        let run: SOPRun?
        let nodes: [SOPOutline.Node]
        var next: SOPOutline.Node? {
            guard let run, nodes.indices.contains(run.confirmed.count) else { return nil }
            return nodes[run.confirmed.count]
        }
    }

    enum Action {
        case choose(Entry)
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
    }

    let model: Workspace
    private let journal: SOPJournal
    private let customer: OmniCustomerScope?
    private let writer: OmniTaskWriter
    private let reader: OmniPlanReader
    private var job: Task<Void, Never>?

    @Published private(set) var snapshot: SOPJournal.Snapshot?
    @Published private(set) var review: Review?
    @Published private(set) var busy = false
    @Published private(set) var problem: String?

    init(model: Workspace, customer: OmniCustomerScope?, writer: OmniTaskWriter, reader: OmniPlanReader,
         preview: SOPPreview? = nil) {
        self.model = model
        self.customer = customer
        self.journal = SOPJournal(home: model.files.home)
        self.writer = writer
        self.reader = reader
        if let preview {
            self.review = Review(preview: preview, run: nil, nodes: preview.outline.nodes)
        }
    }

    func open() {
        guard !busy, snapshot == nil else { return }
        do {
            snapshot = try journal.read()
            if snapshot?.run != nil { review = nil }
            problem = nil
        } catch {
            review = nil
            problem = SOPJournal.Policy.unavailable.message
        }
    }

    func visible(_ review: Review) -> Bool {
        guard self.review?.id == review.id, review.preview.version == model.plans.generation, !busy else { return false }
        do {
            try SOPPreview.checkAccess(model, permit: review.preview.permit)
            try review.preview.source.check(model)
            return true
        } catch { return false }
    }

    func cancel() { job?.cancel() }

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
                try SOPPreview.checkAccess(model, permit: model.omniRefresh.permit)
                guard try journal.read() == snapshot else { throw SOPJournal.Policy.stale }
                let result = try await perform(action, snapshot: snapshot, current: current)
                try Task.checkCancellation()
                guard try journal.read() == result.0 else { throw SOPJournal.Policy.stale }
                self.snapshot = result.0
                self.review = result.1
            } catch {
                // A cancelled or rejected request may already have a durable
                // reservation. Never re-use the snapshot from before dispatch.
                self.snapshot = try? journal.read()
                self.review = nil
                if self.snapshot == nil {
                    problem = SOPJournal.Policy.unavailable.message
                } else if case .match = action {
                    problem = Message.mismatch
                } else if self.snapshot?.run?.pending != nil {
                    problem = Message.unresolved
                } else if error is TaskNotCreated {
                    problem = Message.rejected
                } else {
                    let known = [SOPPreview.noProjects, SOPPreview.sourceChanged, SOPPreview.selection,
                                 SOPOutline.Policy.empty, SOPOutline.Policy.full, SOPOutline.Policy.invalid,
                                 SOPJournal.Policy.stale, PlanArchivePolicy.full, PlanWorkScope.unavailable]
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
        let next: SOPJournal.Snapshot
        switch action {
        case .choose(let entry):
            guard snapshot.run == nil else { throw stale }
            let preview = try await SOPPreview.prepare(entry, in: model, customer: customer)
            return (snapshot, Review(preview: preview, run: nil, nodes: preview.outline.nodes))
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
            try Task.checkCancellation()
            return (try journal.close(snapshot), nil)
        }
        try Task.checkCancellation()
        guard let run = next.run, let entry = model.materialEntry(run.key) else { throw stale }
        let fresh = try await SOPPreview.prepare(entry, in: model, customer: customer, inspecting: true)
        try SOPDispatch.inspect(run, preview: fresh, model: model)
        return (next, Review(preview: fresh, run: run, nodes: try run.nodes(in: fresh)))
    }
}
