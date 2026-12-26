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
    private let targets: [OmniTarget]
    var count: Int { targets.count }
    static let empty = Problem("当前结果没有可分拣的独立收件箱任务。任务组、子任务和重复任务请单独处理。")

    @MainActor init(visible: [PlanItem], version: UUID, store: PlanStore) throws {
        try store.checkRevision(version)
        guard visible.count <= PlanPolicy.maxRemote else { throw PlanPolicy.invalid }
        let index = try OmniTarget.Index(store)
        guard index.work.allowsProject(nil) else { throw OmniAction.restricted }
        var seen = Set<UUID>()
        var eligible = [OmniTarget]()
        for item in visible {
            guard seen.insert(item.id).inserted else { throw OmniAction.stale }
            guard item.origin == .omniFocus, item.project == nil, !item.missing,
                  item.status == .todo || item.status == .doing,
                  let target = try? index.target(item), !target.group, target.parent == nil else { continue }
            eligible.append(target)
        }
        guard !eligible.isEmpty else { throw Self.empty }
        self.version = version
        targets = eligible
    }

    @MainActor func draft(at offset: Int, store: PlanStore) throws -> OmniEditDraft {
        guard targets.indices.contains(offset) else { throw OmniAction.stale }
        try store.checkRevision(offset == .zero ? version : store.generation)
        let expected = targets[offset]
        let index = try OmniTarget.Index(store)
        guard let item = index.current.values.first(where: { $0.remoteID == expected.id }),
              try index.target(item) == expected else { throw OmniAction.stale }
        var form = try OmniEditDraft(target: .edit(item), catalog: index.catalog, items: store.items,
                                     version: store.generation, work: index.work)
        form.routineRevision = expected.modified
        return form
    }
}

struct OmniInboxSheet: View {
    let model: Workspace
    let queue: OmniInboxQueue
    @Environment(\.dismiss) private var dismiss
    @UIState private var offset = Int.zero
    @UIState private var card: OmniEditDraft?
    @UIState private var problem: String?

    var body: some View {
        Group {
            if let card {
                OmniTaskEditor(model: model, draft: card, creationHeader: { form in
                    AnyView(HStack {
                        Text("收件箱分拣 \(offset + OmniWritePolicy.one) / \(queue.count)").font(.headline)
                        Spacer()
                        Button("跳过", action: advance).disabled(form.changed)
                            .keyboardShortcut(.rightArrow, modifiers: .command)
                            .help("有未保存的改动时无法跳过")
                    }.padding(.horizontal, PlannerLayout.margin).frame(height: PlannerLayout.topHeight))
                }) { result in
                    switch result {
                    case .saved: advance()
                    case .needsRefresh: dismiss()
                    }
                }.id(card.id)
            } else if let problem {
                VStack(spacing: MistLayout.interval) {
                    Text(problem)
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                }.padding(PlannerLayout.margin).frame(width: Desktop.sheetWidth)
            } else {
                ProgressView().padding(PlannerLayout.margin)
            }
        }
        .onAppear { if card == nil && problem == nil { load() } }
    }

    private func advance() {
        offset += OmniWritePolicy.one
        if offset == queue.count { dismiss() } else { load() }
    }

    private func load() {
        do {
            guard model.omniEnabled, !model.omniRefresh.requiresRefresh else { throw OmniWritePolicy.refresh }
            card = try queue.draft(at: offset, store: model.plans)
        } catch {
            card = nil
            problem = error.localizedDescription
        }
    }
}
