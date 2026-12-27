import SwiftUI
import IsleCore

private enum BriefingResultUI {
    typealias Format = PlanReport.Format
    static let notes = "历史纪要", materials = "资料变化"
    static let empty = "当前范围没有可核实的历史纪要。"
    static let noDecision = "这篇纪要未提取到可核对的会议结论。"
    static let noChoice = "尚未选择历史纪要，简报未引用会议结论。"
    static let modified = "按文档修改时间排列。修改时间不能确定开会日期。"
    static let choose = "选择纪要", clear = "移除本次引用", more = "显示更多纪要"
    static let noTasks = "所选范围内没有可列出的成果、待办或风险。"
    static let noRows = "暂无记录", sourceLoading = "正在核对原文…"
    static let pageSize = MaterialReviewUI.maxRows
    static let titleLines = 2

    static func dateRange(_ page: BriefingSession) -> String {
        let interval = Format.date(page.since) + " 至 " + Format.date(page.now, time: true)
        return [interval, page.customer.sources.label, "上次同步 " + Format.date(page.lastSync, time: true)]
            .joined(separator: Format.separator)
    }

    static func date(_ source: MeetingBriefSource) -> String {
        "修改于 " + Format.date(source.modified, time: true)
    }

    static func conclusion(_ decision: MeetingBriefDecision) -> String {
        "第 \(decision.line) 行" + Format.separator + decision.text
    }

    static func heading(_ section: CustomerBriefing.Section) -> String {
        section.title + Format.separator + String(section.total)
    }

    static func task(_ item: PlanItem) -> String {
        item.status.label + Format.separator + "任务实例 " + item.reviewIdentity.uuidString
    }
}

/// This view is keyed by edition so a refreshed scope cannot inherit a
/// selection, open preview, or pending request from an earlier briefing.
struct BriefingViewResult: View {
    private typealias UI = BriefingResultUI
    @ObservedObject var model: Workspace
    let page: BriefingSession
    let occurrence: String?
    let invalidate: () -> Void
    @UIState private var previewKey: EntryKey?
    @UIState private var preview: Entry?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: MeetingUI.gap) {
            Divider()
            Text(verbatim: page.label).font(.title3.bold())
            Text(verbatim: UI.dateRange(page)).font(.callout).foregroundStyle(.secondary)
            if let sources = page.sources {
                BriefingViewHistory(rows: sources.rows.filter { $0.occurrence != occurrence },
                                     inspect: { previewKey = $0 }, verify: { key in
                    do {
                        let entry = try await page.preview(key, in: model)
                        guard !Task.isCancelled else { return false }
                        if entry.id == key && page.current(model) { return true }
                    } catch { if Task.isCancelled { return false } }
                    invalidate()
                    return false
                })
            }
            if page.briefing.isEmpty { Text(UI.noTasks).foregroundStyle(.secondary) }
            else {
                ForEach(page.briefing.sections) { section in
                    tasks(section)
                }
            }
            ForEach(page.briefing.notices.indices, id: \.self) { index in
                Text(verbatim: page.briefing.notices[index]).font(.callout).foregroundStyle(.secondary)
            }
            if let materials = page.materials {
                Divider()
                Text(UI.materials).font(.headline)
                BriefingViewMaterials(rows: materials.rows) { previewKey = $0 }
            }
        }
        .disabled(previewKey != nil)
        .overlay { if previewKey != nil { ProgressView(UI.sourceLoading) } }
        .task(id: previewKey) { [previewKey] in if let previewKey { await inspect(previewKey) } }
        .sheet(item: $preview) { entry in
            VStack {
                if page.current(model) {
                    MaterialPreview(entry: entry, quote: nil, canOpen: false, model: model)
                } else { Text(BriefingUI.stale) }
                Button(MeetingUI.close) { preview = nil }.keyboardShortcut(.cancelAction)
            }.padding(.bottom, MeetingUI.gap)
        }
    }

    private func tasks(_ section: CustomerBriefing.Section) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Divider()
            Text(verbatim: UI.heading(section)).font(.headline)
            if section.rows.isEmpty { Text(UI.noRows).foregroundStyle(.secondary) }
            ForEach(section.rows) { row in
                DisclosureGroup {
                    Text(verbatim: UI.task(row.item)).font(.caption).textSelection(.enabled)
                } label: {
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        Text(verbatim: row.title)
                        Text(verbatim: row.source).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func inspect(_ key: EntryKey) async {
        do {
            let value = try await page.preview(key, in: model)
            guard !Task.isCancelled, previewKey == key else { return }
            guard page.current(model), value.id == key else { invalidate(); return }
            preview = value
            previewKey = nil
        } catch {
            guard !Task.isCancelled, previewKey == key else { return }
            invalidate()
        }
    }
}

private struct BriefingViewHistory: View {
    typealias UI = BriefingResultUI
    let rows: [MeetingBriefSource]
    let inspect: (EntryKey) -> Void
    let verify: (EntryKey) async -> Bool
    @UIState private var candidate: EntryKey?
    @UIState private var chosen: EntryKey?
    @UIState private var choosing = false
    @UIState private var limit = UI.pageSize

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Divider()
            Text(UI.notes).font(.headline)
                .task(id: candidate) { [candidate] in
                    guard let candidate, await verify(candidate), !Task.isCancelled,
                          self.candidate == candidate else { return }
                    chosen = candidate
                    self.candidate = nil
                }
            if candidate != nil { ProgressView(UI.sourceLoading) }
            if rows.isEmpty { Text(UI.empty).foregroundStyle(.secondary) }
            else {
                Text(UI.modified).font(.callout).foregroundStyle(.secondary)
                if let source = rows.first(where: { $0.id == chosen }) {
                    selection(source)
                } else { Text(UI.noChoice).foregroundStyle(.secondary) }
                DisclosureGroup(UI.choose, isExpanded: $choosing) {
                    LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                        ForEach(rows.prefix(limit)) { row in
                            Button {
                                chosen = nil
                                candidate = row.id
                                choosing = false
                            } label: {
                                VStack(alignment: .leading, spacing: MistLayout.compact) {
                                    Text(verbatim: row.title).lineLimit(UI.titleLines).help(row.title)
                                    Text(verbatim: UI.date(row)).font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        if limit < rows.count {
                            Button(UI.more) { limit += UI.pageSize }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func selection(_ source: MeetingBriefSource) -> some View {
        Text(verbatim: source.title).fontWeight(.medium)
        Text(verbatim: UI.date(source)).font(.caption).foregroundStyle(.secondary)
        if source.decisions.isEmpty { Text(UI.noDecision).foregroundStyle(.secondary) }
        ForEach(source.decisions, id: \.line) { decision in
            Text(verbatim: UI.conclusion(decision)).textSelection(.enabled)
        }
        HStack {
            Button(BriefingUI.inspect) { inspect(source.id) }
            Button(UI.clear) { chosen = nil }
        }
    }
}
