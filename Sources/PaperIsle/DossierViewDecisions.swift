import SwiftUI
import IsleCore

struct DossierDecisionsPanel: View {
    private enum UI {
        typealias Format = PlanReport.Format
        static let pageSize = MaterialReviewUI.maxRows
        static let titleLines = 2
        static let scope = "摘自已保存纪要的「会议结论」。行号对应原文，文档修改时间不能确定会议日期。"
        static let emptyNotes = "当前项目没有可核实的会议结论。"
        static let emptyMaterials = "当前项目没有可核实的关联资料。"
        static let moreNotes = "显示更多纪要", moreMaterials = "显示更多资料"
        static func notes(_ count: Int) -> String { "决策来源 · \(count) 篇纪要" }
        static func materials(_ count: Int) -> String { "关联资料 · \(count) 份" }
        static func unavailable(_ count: Int) -> String {
            "有 \(count) 份资料或纪要无法核实内容或项目归属，已隐藏。"
        }
        static func noteDetail(_ source: MeetingBriefSource) -> String {
            source.citation.entry.library.name + Format.separator + "文档修改于 " + Format.date(source.modified, time: true)
        }
        static func materialDetail(_ item: ProjectDelivery.Material) -> String {
            [item.library, item.project ? DeliveryUI.link : nil,
             item.linkedTasks > .zero ? DeliveryUI.taskCount(item.linkedTasks) : nil]
                .compactMap { $0 }.joined(separator: Format.separator)
        }
        static func line(_ number: Int) -> String { "第 \(number) 行" }
        static func inspect(_ title: String, _ detail: String) -> String {
            [BriefingUI.inspect, title, detail].joined(separator: Format.separator)
        }
    }

    let decisions: ProjectDossierDecisions
    let preview: (EntryKey) -> Void
    @UIState private var noteLimit = UI.pageSize
    @UIState private var materialLimit = UI.pageSize

    var body: some View {
        LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
            if decisions.unavailable > .zero {
                Text(verbatim: UI.unavailable(decisions.unavailable)).font(.callout).foregroundStyle(.secondary)
            }
            Text(verbatim: UI.notes(decisions.rows.count)).font(.headline).accessibilityAddTraits(.isHeader)
            if decisions.rows.isEmpty {
                Text(UI.emptyNotes).foregroundStyle(.secondary)
            } else {
                Text(UI.scope).font(.callout).foregroundStyle(.secondary)
                ForEach(decisions.rows.prefix(noteLimit)) { source in
                    note(source)
                }
                if noteLimit < decisions.rows.count {
                    Button(UI.moreNotes) { noteLimit += UI.pageSize }
                }
            }
            Divider()
            Text(verbatim: UI.materials(decisions.materials.count)).font(.headline).accessibilityAddTraits(.isHeader)
            if decisions.materials.isEmpty {
                Text(UI.emptyMaterials).foregroundStyle(.secondary)
            }
            ForEach(decisions.materials.prefix(materialLimit)) { item in
                if let title = item.title, !title.clean.isEmpty {
                    reference(item.id, title: title, detail: UI.materialDetail(item))
                } else {
                    Text(DeliveryUI.missing).foregroundStyle(.secondary)
                }
            }
            if materialLimit < decisions.materials.count {
                Button(UI.moreMaterials) { materialLimit += UI.pageSize }
            }
        }
    }

    private func note(_ source: MeetingBriefSource) -> some View {
        LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
            reference(source.id, title: source.title, detail: UI.noteDetail(source))
            ForEach(source.decisions, id: \.line) { decision in
                HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
                    Text(verbatim: UI.line(decision.line)).font(.caption).monospacedDigit()
                        .foregroundStyle(.secondary).fixedSize()
                    Text(verbatim: decision.text).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func reference(_ id: EntryKey, title: String, detail: String) -> some View {
        HStack(spacing: MistLayout.interval) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: title).fontWeight(.medium).lineLimit(UI.titleLines).help(title)
                Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button(BriefingUI.inspect) { preview(id) }
                .controlSize(.small).fixedSize()
                .accessibilityLabel(UI.inspect(title, detail))
        }
    }
}
