import SwiftUI
import IsleCore

enum MaintenanceSection: String, CaseIterable, Identifiable {
    case pending = "待核对变化", all = "全部引文", impacts = "来源与影响", excerpts = "历史摘录"
    case unavailable = "来源异常", handled = "已保留原引文", links = "失效链接"
    var id: Self { self }

    func includes(_ item: CitationFinding, kept: Bool) -> Bool {
        switch self {
        case .all: true
        case .pending: item.state != .matched && !kept
        case .handled: kept
        case .unavailable: item.state == .unavailable || item.state == .missing || item.state == .limited
        default: false
        }
    }
}

struct MaintenanceSources: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let report: CitationPanelSession.Report
    let show: (EntryKey) -> Void

    private struct Impact: Identifiable {
        var id: EntryKey { entry.id }
        let entry: Entry
        var notes = Set<EntryKey>()
        var issues = 0
        var topics = 0
        var clips = 0
    }

    private var impacts: [Impact] {
        var rows = [EntryKey: Impact]()
        for item in report.findings {
            guard case .available(let source) = item.link.resolution else { continue }
            let key = source.id
            rows[key, default: Impact(entry: source.entry)].notes.insert(item.id.note)
            if item.state != .matched { rows[key]?.issues += 1 }
            if case .topic = item.link.citation.kind { rows[key]?.topics += 1 }
        }
        for clip in model.clippings.items {
            let target = model.clippings.target(clip)
            rows[target.key]?.clips += 1
        }
        return rows.values.sorted { first, second in
            if first.issues != second.issues { return first.issues > second.issues }
            return first.entry.doc.title.localizedStandardCompare(second.entry.doc.title) == .orderedAscending
        }
    }

    var body: some View {
        let rows = impacts
        let allowed = try? store.preferences.workScope.resolve(catalog: model.omniEnabled ? store.catalog : nil)
        let visible = Set(store.items.lazy.filter {
            !$0.missing && ($0.origin != .omniFocus || model.omniEnabled) && allowed?.includes($0) == true
        }.map(\.id))
        if rows.isEmpty { Text("当前范围没有可核实的引文来源。") }
        ForEach(rows) { row in
            let count = store.materialIndex.tasks(for: row.id).filter(visible.contains).count
            VStack(alignment: .leading, spacing: CitationUI.small) {
                Text(verbatim: row.entry.doc.title).font(.headline)
                Text(verbatim: row.entry.libraryName).foregroundStyle(.secondary)
                if report.analysis.changedSources.contains(row.id) { Text("来源版本已变化").foregroundStyle(.orange) }
                Text("引用笔记 \(row.notes.count) 篇 · 专题引文 \(row.topics) 处 · 非一致 \(row.issues) 处")
                Text("本机摘录 \(row.clips) 条 · 当前工作范围关联任务 \(count) 项")
                Button("查看相关引文") { show(row.id) }
                Divider()
            }
        }
    }
}

struct MaintenanceClippings: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: ClippingStore
    let report: CitationPanelSession.Report
    let open: (Clipping) -> Void

    var body: some View {
        let clips = store.items.filter {
            report.analysis.visible.contains($0.key) && report.analysis.visible.contains(store.target($0).key)
        }
        if let issue = store.issue { Text(issue).foregroundStyle(.red) }
        if clips.isEmpty { Text("当前目录和筛选范围内没有历史摘录。") }
        ForEach(clips) { item in
            VStack(alignment: .leading, spacing: CitationUI.small) {
                Text(verbatim: item.attribution).font(.headline)
                Text(verbatim: item.quote).lineLimit(CitationUI.lines)
                if store.relocated[item.id] != nil { Text("已确认新位置").foregroundStyle(.secondary) }
                if model.markdownNotices[item.key.library] != nil {
                    Text("来源暂时不可用").foregroundStyle(.secondary)
                } else {
                    Button("在摘录本核对位置…") { open(item) }
                }
                Divider()
            }
        }
    }
}
