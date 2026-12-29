import SwiftUI
import IsleCore

private struct PlanQuadrantConfirmation: View {
    let move: PlanQuadrantMove
    let submit: () async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var busy = false
    @UIState private var issue: String?

    private func labels(_ tags: [PlanFacet]) -> String {
        tags.isEmpty ? "无" : tags.map(\.fullName).joined(separator: "、")
    }

    var body: some View {
        let before = move.item.tags
        let removed = before.filter { !move.next.contains($0) }
        let added = move.next.filter { !before.contains($0) }
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text("确认更改 OmniFocus 标签").font(.title3.weight(.semibold))
            Text(verbatim: move.item.title).lineLimit(2)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    LabeledContent("移除", value: labels(removed))
                    LabeledContent("添加", value: labels(added))
                    LabeledContent("保留", value: labels(before.filter { move.next.contains($0) }))
                }
            }.frame(maxHeight: PlanQuadrantUI.choiceWidth)
            Text("只提交标签变化，计划日、截止日、项目和本机备注保持不变。")
                .font(.callout).foregroundStyle(Ink.secondary)
            if let issue { Text(issue).foregroundStyle(.red) }
            HStack {
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认写入 OmniFocus") {
                    guard !busy else { return }
                    busy = true
                    Task { @MainActor in
                        defer { busy = false }
                        do { try await submit() } catch { issue = error.localizedDescription }
                    }
                }.themedPrimary()
            }
        }
        .padding(PlannerLayout.margin).frame(width: PlanQuadrantUI.sheet)
        .disabled(busy).interactiveDismissDisabled(busy).mistSheet().foregroundStyle(Ink.primary)
    }
}

extension PlanCenter {
    private func quadrantLinks() throws -> [TaskLink] {
        model.taskLinks.reload()
        if let issue = model.taskLinks.issue { throw Problem(issue) }
        return model.taskLinks.items
    }

    func quadrantSettings(_ page: PlanQuadrantPage, createGroup: Bool) -> some View {
        PlanQuadrantConfigSheet(page: page, createGroup: createGroup, canBuild: canBuildGroup,
                                catalog: model.omniEnabled ? store.catalog : nil, save: { config in
            guard viewingQuadrants, !entering, !importing, request == page.input.request else {
                throw PlanArchivePolicy.stale
            }
            try store.updateQuadrantConfig(config, directory: page.directory, version: request.version)
            quadrantSettingsRevision = UUID()
            dialog = nil
            feedback = config == nil ? "已重置四象限设置，任务标签已保留。" : "已保存四象限设置。"
        }, submit: { plan in
            guard canBuildGroup, !model.inProgress, viewingQuadrants, request == page.input.request,
                  case .quadrantSettings = dialog else { throw PlanArchivePolicy.stale }
            defer { model.updateOmniRefresh() }
            let exclusive = try await OmniTagWriteback.apply(plan, store: store, sync: sync,
                preferences: { model.extensions }, reader: completionReader, links: quadrantLinks)
            quadrantSettingsRevision = UUID()
            dialog = nil
            feedback = exclusive ? "已核对并绑定互斥标签组。" : "已绑定标签组，OmniFocus 未开启互斥。纸屿换标时会保留单个象限。"
        })
    }

    func quadrantConfirmation(_ move: PlanQuadrantMove, draft: OmniEditDraft) -> some View {
        PlanQuadrantConfirmation(move: move) {
            guard !model.inProgress, !entering, !importing, !writes.busy, viewingQuadrants || viewingTaskBoard,
                  case .quadrantMove = dialog else { throw OmniWritePolicy.busy }
            guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            // Submit exactly the previewed edit. apply rechecks disk revision,
            // extension authorization, the remote baseline and the write lease.
            guard model.omniEnabled, case .quadrantMove(let shown, _) = dialog,
                  shown.version == move.version, shown.item == move.item, shown.next == move.next,
                  draft.version == move.version, draft.id == move.item.remoteID,
                  draft.values.tagIDs == move.next.map(\.id) else { throw PlanArchivePolicy.stale }
            defer { model.updateOmniRefresh() }
            let result = try await writes.apply(draft, store: store, sync: sync, preferences: { model.extensions },
                                                writer: completionWriter, reader: completionReader, links: quadrantLinks)
            dialog = nil
            switch result {
            case .saved: feedback = "已写入并核对 OmniFocus 标签。"
            case .needsRefresh(let message): problem = message
            }
        }
    }
}
