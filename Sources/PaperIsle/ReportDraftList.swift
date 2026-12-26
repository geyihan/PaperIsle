import SwiftUI

struct ReportDraftList: View {
    let entries: [ReportArchive.Listing]
    let unreadable: Int
    let open: (ReportArchive.Listing) -> Void
    let remove: (ReportArchive.Listing) -> Void
    let close: () -> Void
    @UIState private var pendingRemoval: ReportArchive.Listing?

    init(entries: [ReportArchive.Listing], unreadable: Int, open: @escaping (ReportArchive.Listing) -> Void, remove: @escaping (ReportArchive.Listing) -> Void, close: @escaping () -> Void) {
        self.entries = entries; self.unreadable = unreadable
        self.open = open; self.remove = remove; self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.spacing) {
            HStack {
                Text(UI.title).font(.headline)
                Spacer(minLength: UI.spacing)
                Button(UI.closeTitle, action: close).keyboardShortcut(.cancelAction)
            }
            if unreadable > 0 {
                Label(UI.unreadableText(unreadable), systemImage: UI.warningIcon)
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if entries.isEmpty {
                VStack(spacing: UI.spacing) {
                    Image(systemName: UI.emptyIcon).font(.title2).foregroundStyle(.secondary)
                    Text(UI.emptyTitle).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView { LazyVStack(spacing: UI.spacing) { ForEach(entries) { row($0) } } }
            }
        }
        .padding(UI.padding)
        .frame(minWidth: UI.minWidth, minHeight: UI.minHeight)
        .alert(UI.deleteTitle, isPresented: alertPresented, presenting: pendingRemoval) { target in
            Button(UI.deleteAction, role: .destructive) { pendingRemoval = nil; remove(target) }
            Button(UI.cancelAction, role: .cancel) { pendingRemoval = nil }
        } message: { target in
            Text(verbatim: title(target) + PlanReport.Format.paragraph + UI.deleteMessage)
        }
    }

    private var alertPresented: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    }

    private func title(_ entry: ReportArchive.Listing) -> String {
        let kind = UI.entryTitle(kind: kindTitle(entry), date: entry.context.date)
        let format = entry.schema == ReportPolicy.legacy ? UI.legacy : UI.current
        return [kind, format, String(entry.id.uuidString.prefix(UI.identifierLength))]
            .joined(separator: PlanReport.Format.separator)
    }

    private func row(_ entry: ReportArchive.Listing) -> some View {
        HStack(spacing: UI.spacing) {
            VStack(alignment: .leading, spacing: UI.tightSpacing) {
                Text(verbatim: title(entry)).help(title(entry))
                    .font(.subheadline.weight(.medium)).lineLimit(UI.titleLines)
                Text(UI.metaText(saved: entry.saved, versions: entry.versions))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(UI.metaLines)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(UI.openTitle) { open(entry) }.buttonStyle(.borderedProminent).controlSize(.small).fixedSize()
            Button(role: .destructive) { pendingRemoval = entry } label: { Image(systemName: UI.deleteIcon) }
                .buttonStyle(.borderless).accessibilityLabel(UI.deleteAction + title(entry)).help(UI.deleteAction)
        }
        .padding(UI.rowPadding)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: UI.cardRadius))
    }

    private func kindTitle(_ entry: ReportArchive.Listing) -> String {
        switch entry.context.kind {
        case .day: return UI.dayKind
        case .week: return UI.weekKind
        case .project: return UI.projectKind
        case .month: return UI.month
        case .quarter: return UI.quarter
        case .retrospective: return UI.review
        }
    }

    private enum UI {
        static let title = "报告草稿", closeTitle = "关闭", openTitle = "继续", emptyTitle = "暂无报告草稿"
        static let deleteAction = "删除", cancelAction = "取消", deleteTitle = "删除报告草稿"
        static let deleteMessage = "将同时删除该草稿及全部历史版本，此操作无法撤销。"
        static let legacy = "兼容旧版", current = "新版", identifierLength = 8
        static let dayKind = "日报", weekKind = "周报", projectKind = "项目交付报告"
        static let month = "工作月报", quarter = "工作季报", review = "智能周复盘"
        static let warningIcon = "exclamationmark.triangle.fill", emptyIcon = "doc.text", deleteIcon = "trash"
        static let padding: CGFloat = 14, rowPadding: CGFloat = 10, spacing: CGFloat = 8, tightSpacing: CGFloat = 4
        static let minWidth: CGFloat = 300, minHeight: CGFloat = 220, cardRadius: CGFloat = 8, titleLines = 2, metaLines = 2
        static func unreadableText(_ count: Int) -> String { "有 \(count) 份草稿无法读取" }
        static func entryTitle(kind: String, date: Date) -> String { "\(kind) · \(date.formatted(date: .numeric, time: .omitted))" }
        static func metaText(saved: Date, versions: Int) -> String { "保存于 \(saved.formatted(date: .numeric, time: .shortened)) · \(max(0, versions)) 个历史" }
    }
}
