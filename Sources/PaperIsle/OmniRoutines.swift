import SwiftUI
import IsleCore

/// Confirming a row is never authority to finish a group or a recurring series.
struct OmniEveningCompletion {
    let item: PlanItem
    let version: UUID
    let day: Date
    let filter: PlanFilter
    let zone = TimeZone.current

    @MainActor func draft(store: PlanStore) throws -> OmniEditDraft {
        try store.checkRevision(version)
        try PlanPolicy.validateDate(day)
        let remaining = try DayRoutineModel.eveningSummary(in: store.items, today: day, catalog: store.catalog,
            preferences: store.preferences, filter: filter).remainingToday
        guard zone == .current, remaining.contains(item) else { throw OmniAction.stale }
        let index = try OmniTarget.Index(store)
        let target = try index.target(item)
        guard !target.group else { throw OmniAction.restricted }
        var form = try OmniEditDraft(target: .edit(item), catalog: index.catalog, items: store.items,
                                     version: version, work: index.work)
        form.routineRevision = target.modified
        form.values.completed = true
        return form
    }
}

/// Freeze the visible order. A readback may remove or change later rows,
/// but cannot add arbitrary records to the user's selection.
struct OmniInboxQueue: Identifiable {
    let id = UUID()
    let version: UUID
    private struct Selection {
        let local: UUID
        let occurrence: UUID
        let title: String
        let target: OmniTarget
    }
    private let targets: [Selection]
    private let scope: ExecutionScope
    var count: Int { targets.count }
    static let empty = Problem("当前结果没有可分拣的独立收件箱任务。任务组、子任务和重复任务请单独处理。")

    @MainActor init(visible: [PlanItem], version: UUID, store: PlanStore) throws {
        try store.checkRevision(version)
        guard visible.count <= PlanPolicy.maxRemote else { throw PlanPolicy.invalid }
        let index = try OmniTarget.Index(store)
        guard index.work.allowsProject(nil) else { throw OmniAction.restricted }
        var seen = Set<UUID>()
        var eligible = [Selection]()
        for item in visible {
            guard seen.insert(item.id).inserted else { throw OmniAction.stale }
            guard item.origin == .omniFocus, item.project == nil, !item.missing,
                  item.status == .todo || item.status == .doing,
                  let target = try? index.target(item), !target.group, target.parent == nil else { continue }
            eligible.append(.init(local: item.id, occurrence: item.reviewIdentity, title: item.title, target: target))
        }
        guard !eligible.isEmpty else { throw Self.empty }
        self.version = version
        targets = eligible
        scope = try ExecutionScope(index: index, customer: nil)
    }

    @MainActor func draft(at offset: Int, store: PlanStore, revision: UUID? = nil) throws -> OmniEditDraft {
        guard targets.indices.contains(offset) else { throw OmniAction.stale }
        try store.checkRevision(revision ?? (offset == .zero ? version : store.generation))
        let expected = targets[offset]
        let index = try OmniTarget.Index(store)
        guard let item = index.current[expected.local], item.reviewIdentity == expected.occurrence,
              item.title == expected.title, try index.target(item) == expected.target,
              try ExecutionScope(index: index, customer: nil) == scope else { throw OmniAction.stale }
        var form = try OmniEditDraft(target: .edit(item), catalog: index.catalog, items: store.items,
                                     version: store.generation, work: index.work, execution: scope)
        form.routineRevision = expected.target.modified
        return form
    }
}

/// Each card has a single-use token. Reviewing skips never reintroduces a
/// verified row, even when an old editor callback arrives after a round.
struct ExecutionQueue {
    let count: Int
    private(set) var version: UUID
    private(set) var token = UUID()
    private(set) var verified = Int.zero
    private(set) var skipped = [Int]()
    private(set) var stopped = false
    private var offsets: [Int]
    private var cursor = Int.zero
    var current: Int? { !stopped && offsets.indices.contains(cursor) ? offsets[cursor] : nil }
    var remaining: Int { count - verified - skipped.count }

    init(count: Int, version: UUID) {
        self.count = count
        self.version = version
        offsets = count > .zero && count <= PlanPolicy.maxRemote ? Array(.zero..<count) : []
        stopped = offsets.isEmpty
    }

    enum Result { case saved(UUID), skipped, unknown }
    mutating func finish(_ result: Result, token: UUID) throws {
        guard self.token == token, let index = current else { throw OmniSafety.stale }
        self.token = UUID()
        switch result {
        case .saved(let revision):
            verified += OmniWritePolicy.one
            version = revision
        case .skipped: skipped.append(index)
        case .unknown: stopped = true
        }
        cursor += OmniWritePolicy.one
    }

    mutating func revisit() throws {
        guard current == nil, !stopped, !skipped.isEmpty else { throw OmniSafety.stale }
        offsets = skipped
        cursor = .zero
        skipped = []
        token = UUID()
    }
}

struct OmniInboxSheet: View {
    let model: Workspace
    let queue: OmniInboxQueue
    var body: some View {
        ExecutionSheet(model: model, title: "收件箱分拣", count: queue.count, version: queue.version,
                       draft: { try queue.draft(at: $0, store: model.plans, revision: $1) })
    }
}

struct ExecutionSheet: View {
    let model: Workspace
    let title: String
    let draft: (Int, UUID) throws -> OmniEditDraft
    let batch: ExecutionBatch?
    @Environment(\.dismiss) private var dismiss
    @UIState private var queue: ExecutionQueue
    @UIState private var permit: OmniAutomation.Permit
    @UIState private var card: OmniEditDraft?
    @UIState private var problem: String?

    init(model: Workspace, title: String, count: Int, version: UUID,
         draft: @escaping (Int, UUID) throws -> OmniEditDraft,
         batch: ExecutionBatch? = nil) {
        self.model = model
        self.title = title
        self.draft = draft
        self.batch = batch
        _queue = State(initialValue: .init(count: count, version: version))
        _permit = State(initialValue: model.omniRefresh.permit)
    }

    private var summary: String {
        "共 \(queue.count) 项 · 已核实 \(queue.verified) · 跳过 \(queue.skipped.count) · 未核实 \(queue.remaining)"
    }

    var body: some View {
        Group {
            if let card, let index = queue.current {
                let token = queue.token
                if let batch, batch.mode == .drop {
                    ExecutionDropCard(model: model, batch: batch, index: index, draft: card, summary: summary,
                                      validate: { try validate() }, finish: { advance($0, token: token) }).id(token)
                } else {
                    OmniTaskEditor(model: model, draft: card, creationHeader: { form in
                        AnyView(HStack {
                            Text(title).font(.headline)
                            Text(summary).font(.caption)
                            Spacer()
                            Button("跳过") { advance(.skipped, token: token) }
                                .disabled(!form.values.matches(card.values))
                                .keyboardShortcut(.rightArrow, modifiers: .command)
                                .help("有未保存的改动时无法跳过")
                        }.padding(.horizontal, PlannerLayout.margin).frame(height: PlannerLayout.topHeight))
                    }, sequential: true, mode: batch?.mode, creationCheck: { values in
                        guard queue.token == token, queue.current == index else { throw OmniSafety.stale }
                        try validate()
                        try batch?.check(values, original: card.before)
                    }) { result in
                        switch result {
                        case .saved: advance(.saved(model.plans.generation), token: token)
                        case .needsRefresh: advance(.unknown, token: token)
                        }
                    }.id(token)
                }
            } else if problem != nil || queue.current == nil {
                VStack(spacing: MistLayout.interval) {
                    Text(title).font(.headline)
                    Text(summary)
                    if let problem { Text(problem).foregroundStyle(.red) }
                    else if queue.stopped { Text(OmniSafety.unknown.message) }
                    else if !queue.skipped.isEmpty {
                        Button("复查跳过的任务") {
                            do { try queue.revisit(); load() }
                            catch { problem = error.localizedDescription }
                        }
                    }
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                }.padding(PlannerLayout.margin).frame(width: Desktop.sheetWidth)
            } else { ProgressView().padding(PlannerLayout.margin) }
        }
        .onAppear { if card == nil && problem == nil { load() } }
    }

    private func validate() throws {
        guard permit.current, model.companionEnabled, !model.inProgress, !model.omniRefresh.requiresRefresh,
              model.omniRefresh.reading == nil else { throw OmniWritePolicy.refresh }
        try model.plans.checkRevision(queue.version)
        try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
    }

    private func advance(_ outcome: ExecutionQueue.Result, token: UUID) {
        guard queue.token == token else { return }
        do {
            try queue.finish(outcome, token: token)
            load()
        } catch { card = nil; problem = error.localizedDescription }
    }

    private func load() {
        card = nil
        guard let index = queue.current else { return }
        do {
            try validate()
            card = try draft(index, queue.version)
        } catch { problem = error.localizedDescription }
    }
}
