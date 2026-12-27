import SwiftUI
import IsleCore
import OSLog

/// Freeze the exact task and session when an action starts. Never retarget a
/// picker or confirmation if a refresh or another focus session intervenes.
struct FocusMaterialTarget {
    let item: PlanItem
    let version: UUID
    let sessionID: UUID
    private let permit: OmniAutomation.Permit?

    @MainActor init(model: Workspace, session: FocusSessionState, item: PlanItem) {
        self.item = item
        version = model.plans.generation
        sessionID = session.id
        permit = item.origin == .omniFocus ? model.omniRefresh.permit : nil
    }

    var remaining: Int { max(.zero, MaterialPolicy.perTask - (item.materials?.count ?? .zero)) }

    @MainActor func validate(_ model: Workspace, allowUnrelatedEdits: Bool = false) throws {
        guard let session = model.focusSession, session.id == sessionID,
              session.taskID == item.id, session.reviewIdentity == item.reviewIdentity,
              !item.missing, model.panel == nil, model.canSwitchEditor, !model.editingPlan,
              (allowUnrelatedEdits || model.plans.generation == version), model.plans.issue == nil,
              model.plans.items.first(where: { $0.id == item.id }) == item else {
            throw PlanArchivePolicy.stale
        }
        if item.origin == .omniFocus {
            guard model.omniEnabled, permit?.current == true, !model.omniWrites.busy,
                  model.omniRefresh.reading == nil, !model.omniRefresh.requiresRefresh,
                  let id = item.remoteID, let catalog = model.plans.catalog, catalog.taskIDs.contains(id),
                  ExistingTaskLink.canAttach(item, catalog: catalog) else { throw PlanArchivePolicy.stale }
        }
        let scope = try model.plans.preferences.workScope.resolve(catalog: model.omniEnabled ? model.plans.catalog : nil)
        guard scope.includes(item) else { throw PlanWorkScope.outside }
    }

    @MainActor func selection(in model: Workspace) throws -> FocusMaterialSelection {
        try validate(model)
        guard item.canAddMaterials, remaining > .zero else { throw MaterialPolicy.limit }
        return FocusMaterialSelection(target: self, snapshot: TaskDocumentSnapshot(
            version: version, shelves: model.shelves, state: model.local, indexes: model.indexes))
    }

    @MainActor func attachCurrent(_ entry: Entry, in model: Workspace) throws {
        try validate(model)
        guard item.canAddMaterials, model.activeEditorID == nil, model.selected?.id == entry.id,
              model.isTaskSourceCurrent(entry), !item.documentKeys.contains(entry.id) else {
            throw ExistingTaskLink.staleDocument
        }
        // Keep the original primary-source shortcut for empty local tasks only.
        if item.origin == .local, item.documentKeys.isEmpty {
            var updated = item
            updated.key = entry.id
            updated.libraryName = entry.library.name
            try model.plans.checkRevision(version)
            try model.plans.save(updated, replacing: item)
        } else {
            try model.plans.setMaterial(.init(key: entry.id, anchor: nil), on: item, linked: true, version: version)
        }
    }

    @MainActor func remove(_ link: TaskMaterial, in model: Workspace) throws {
        try validate(model)
        // Missing documents may still be unlinked. No library access is required.
        try model.plans.setMaterial(link, on: item, linked: false, version: version)
    }

    @MainActor func open(_ entry: Entry, in model: Workspace) throws {
        try validate(model)
        guard model.isTaskSourceCurrent(entry) else { throw ExistingTaskLink.staleDocument }
        try model.plans.checkRevision(version)
        if item.key == entry.id {
            try model.revealPlan(item)
        } else if let link = item.materials?.first(where: { $0.key == entry.id }) {
            try model.revealPlan(PlanItem(title: item.title, key: link.key, anchor: link.anchor))
        } else { throw MaterialPolicy.invalid }
    }
}

struct FocusMaterialSelection: Identifiable {
    let target: FocusMaterialTarget
    let snapshot: TaskDocumentSnapshot
    var id: UUID { snapshot.version }

    @MainActor func append(_ choices: [QuickOpenTarget], in model: Workspace) throws {
        guard !choices.isEmpty, snapshot.version == target.version else { throw MaterialPolicy.invalid }
        guard choices.count <= target.remaining else { throw MaterialPolicy.limit }
        try target.validate(model)
        let links = try choices.map { choice in
            let entry = try snapshot.resolve(choice, in: model.shelves)
            return TaskMaterial(key: entry.id, anchor: nil)
        }
        try model.plans.changeMaterials(.append(links), on: target.item, version: target.version)
    }
}

struct FocusMaterialsView: View {
    private enum UI {
        static let title = "关联文档"
        static let empty = "尚未关联知识库文档"
        static let primary = "主来源"
        static let add = "添加资料…"
        static let current = "关联当前文档"
        static let create = "将专注备注保存为笔记…"
        static let remove = "解除资料关联"
        static let confirm = "解除此资料关联？"
        static let detail = "仅移除本机任务中的补充资料和对应摘录，不删除原文。"
        static let cancel = "取消"
        static let added = "已关联资料。"
        static let removed = "已解除关联。"
        static let line = 1
    }
    private struct Removal {
        let target: FocusMaterialTarget
        let link: TaskMaterial
    }
    @ObservedObject var model: Workspace
    let target: FocusMaterialTarget
    let create: (FocusMaterialTarget) throws -> Void
    @UIState private var picker: FocusMaterialSelection?
    @UIState private var removal: Removal?
    @UIState private var notice: String?
    @UIState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(UI.title).font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
                Spacer()
                Button(UI.add) {
                    perform { picker = try target.selection(in: model) }
                }
                .controlSize(.small)
                .disabled(model.inProgress || !target.item.canAddMaterials || target.remaining == .zero)
                .popover(item: $picker) { selection in
                    TaskDocumentPicker(snapshot: selection.snapshot, close: { picker = nil }, attach: { _ in
                        throw MaterialPolicy.invalid
                    }, excluding: Set(selection.target.item.documentKeys), capacity: selection.target.remaining,
                        collect: { choices in
                            try selection.append(choices, in: model)
                            picker = nil
                            notice = UI.added
                        })
                }
            }
            if target.item.documentKeys.isEmpty {
                Text(UI.empty).font(.caption).foregroundStyle(Ink.secondary)
            }
            ForEach(target.item.documentKeys, id: \.self) { key in row(key) }
            if let entry = model.selected, model.activeEditorID == nil, !target.item.documentKeys.contains(entry.id) {
                Button(UI.current) {
                    perform(UI.added) { try target.attachCurrent(entry, in: model) }
                }
                .controlSize(.small)
                .disabled(model.inProgress || !target.item.canAddMaterials || target.remaining == .zero)
            }
            Button(UI.create) { perform { try create(target) } }
                .controlSize(.small)
                .disabled(model.inProgress || model.writable.first(where: { $0.mode == .local }) == nil)
            if let issue { Text(verbatim: issue).font(.caption).foregroundStyle(.red) }
            else if let notice { Text(verbatim: notice).font(.caption).foregroundStyle(Ink.secondary) }
        }
        .confirmationDialog(UI.confirm, isPresented: Binding(get: { removal != nil },
            set: { if !$0 { removal = nil } }), titleVisibility: .visible, presenting: removal) { request in
            Button(UI.remove, role: .destructive) {
                perform(UI.removed) { try request.target.remove(request.link, in: model) }
            }
            Button(UI.cancel, role: .cancel) {}
        } message: { _ in Text(UI.detail) }
    }

    private func row(_ key: EntryKey) -> some View {
        let entry = model.materialEntry(key)
        let link = target.item.materials?.first { $0.key == key }
        return HStack(spacing: MistLayout.gap) {
            Button {
                guard let entry else { return }
                perform { try target.open(entry, in: model) }
            } label: {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    Text(verbatim: entry?.doc.title ?? MaterialPolicy.unavailable)
                    Text(verbatim: entry?.libraryName ?? key.document.uuidString)
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
                .lineLimit(UI.line).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(entry == nil || model.inProgress)
            if let link {
                IconButton("minus.circle", UI.remove) { removal = Removal(target: target, link: link) }
                    .accessibilityHint(entry?.doc.title ?? MaterialPolicy.unavailable)
            } else {
                Text(UI.primary).font(.caption).foregroundStyle(Ink.secondary)
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func perform(_ message: String? = nil, action: () throws -> Void) {
        notice = nil
        issue = nil
        do {
            try action()
            notice = message
        } catch {
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Focus material operation rejected")
        }
    }
}
