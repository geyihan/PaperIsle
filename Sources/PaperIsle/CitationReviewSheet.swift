import SwiftUI
import IsleCore

enum CitationUI {
    static let panelID = "citationReview", title = "核对引文", command = title + "…"
    static let icon = "quote.bubble", preview = "预览更新", close = "关闭", back = "返回核对"
    static let check = "开始核对", again = "重新核对", stop = "停止", busy = "正在本机核对…"
    static let before = "已保存的引文", current = "原位置现有文字", after = "更新后"
    static let include = "选中此处", locked = "笔记只读或身份未确认", previewTitle = "引文更新预览"
    static let snapshot = "仅在本机检查当前范围内的摘录和专题引用。不会打开外部链接。"
    static let caution = "原位置的文字可能已变动。请核实来源，每次只选同一篇笔记。"
    static let noWrite = "确认后将所选修改带入编辑器，并暂存为本机草稿。保存后才会更新笔记。"
    static let confirm = "确认并打开编辑器"
    static let none = "未找到可核对的标准引文。", empty = "当前范围没有文档。"
    static let unavailable = "目录或编辑器正在更新，请稍后再核对。"
    static let stale = "文档、勾选或目录范围已改变，请重新核对。"
    static let failed = "无法完成核对，请检查范围和勾选的文档。"
    static let cannotPreview = "未生成预览。请检查引文编号、来源及笔记权限。"
    static let width: CGFloat = 680, height: CGFloat = 548, minimumWidth: CGFloat = 430, minimumHeight: CGFloat = 374
    static let gap: CGFloat = 12, small: CGFloat = 6, inset: CGFloat = 18, lines = 2
    static let ruleWidth: CGFloat = 2
    static let ruleOpacity = 0.45
    static let separator = " · "

    static func scope(_ count: Int) -> String {
        count == 0 ? "检查当前范围内的全部笔记" : "只检查勾选的 \(count) 篇笔记，原文须在当前范围内"
    }

    static func count(_ report: CitationPanelSession.Report) -> String {
        "已查 \(report.inspected) 篇，共 \(report.findings.count) 处引用"
    }

    static func previewLabel(_ count: Int) -> String { count == 0 ? preview : "\(preview)（\(count)）" }

    static func status(_ item: CitationFinding) -> String {
        switch item.state {
        case .matched: return "文字一致"
        case .moved: return "位置已变化"
        case .possibleChange: return "疑似修改"
        case .ambiguous: return "有多处匹配"
        case .incomplete: return "引文不完整"
        case .limited: return "超过核对上限"
        case .missing: return "未找到原文"
        case .unavailable:
            switch item.link.resolution {
            case .unmounted: return "原知识库未挂载"
            case .outsideScope: return "原文不在当前范围"
            case .missing: return "原文档已缺失"
            case .unstable: return "原文身份待核实"
            case .selfReference: return "笔记引用自身"
            case .available: return "无法确认来源"
            }
        }
    }

    static func note(_ item: CitationFinding) -> String {
        let note = item.link.note.entry
        var title = note.libraryName + separator + note.doc.title
        if case .topic(let number, _, _, _, _) = item.link.citation.kind {
            title += separator + TopicReport.Format.marker(number)
        }
        return title
    }

    static func origin(_ item: CitationFinding) -> String {
        var parts = [String]()
        if case .available(let source) = item.link.resolution {
            parts.append(source.entry.libraryName)
            parts.append(source.entry.doc.title)
        }
        switch item.link.citation.kind {
        case let .clipping(library, labels):
            if parts.isEmpty { parts.append(library) }
            parts.append(contentsOf: labels)
        case let .topic(_, _, title, source, locator):
            if parts.isEmpty { parts.append(title) }
            parts.append(source)
            parts.append(locator)
            if let new = item.passage?.locator, new != locator { parts.append("现位于" + new) }
        }
        return "来源　" + parts.joined(separator: separator)
    }
}

@MainActor
struct CitationReviewSheet: View {
    private typealias UI = CitationUI
    @ObservedObject var model: Workspace
    @UIState private var session: CitationPanelSession
    @Environment(\.dismiss) private var dismiss

    init(model: Workspace, session: CitationPanelSession? = nil) {
        self.model = model
        _session = UIState(initialValue: session ?? CitationPanelSession())
    }

    var body: some View {
        let scope = CitationPanelStamp(model)
        let summary = SemanticUI.scopeText(model)
        let current = session.stamp == scope
        VStack(alignment: .leading, spacing: UI.gap) {
            HStack {
                Label(current && session.preview != nil ? UI.previewTitle : UI.title, systemImage: UI.icon)
                    .font(.title2.bold())
                Spacer()
                if current, let report = session.report {
                    Text(verbatim: UI.count(report)).font(.callout).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: UI.small) {
                Text(verbatim: summary).lineLimit(UI.lines).help(summary)
                Text(verbatim: UI.scope(scope.checked.count)).font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if let issue = session.issue { Text(verbatim: issue).foregroundStyle(.red) }
            content(scope, current: current)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            controls(scope, current: current)
        }
        .padding(UI.inset)
        .frame(minWidth: UI.minimumWidth, idealWidth: UI.width, minHeight: UI.minimumHeight, idealHeight: UI.height)
        .onChange(of: scope) { _, new in session.invalidateIfNeeded(new) }
        .onDisappear { session.clear() }
    }

    @ViewBuilder private func content(_ scope: CitationPanelStamp, current: Bool) -> some View {
        if !scope.ready {
            Text(UI.unavailable).foregroundStyle(.secondary)
        } else if current && session.busy {
            ProgressView(UI.busy).controlSize(.small)
        } else if current, let preview = session.preview {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: UI.gap) {
                    Text(UI.noWrite).foregroundStyle(.secondary)
                    ForEach(preview.changes) { change in
                        heading(change.finding)
                        quote(UI.before, change.before)
                        quote(UI.after, change.after, highlight: true)
                        Divider()
                    }
                }
            }
        } else if current, let report = session.report {
            if report.findings.isEmpty {
                Text(report.inspected == 0 ? UI.empty : UI.none).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: UI.gap) {
                        Text(UI.caution).foregroundStyle(.secondary)
                        ForEach(report.findings) { item in
                            row(item)
                            Divider()
                        }
                    }
                }
            }
        } else {
            Text(UI.snapshot).foregroundStyle(.secondary)
        }
    }

    private func heading(_ item: CitationFinding) -> some View {
        VStack(alignment: .leading, spacing: UI.small) {
            Text(verbatim: UI.note(item)).font(.headline)
            Text(verbatim: UI.origin(item)).foregroundStyle(.secondary).font(.callout)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func quote(_ title: String, _ value: String, highlight: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: UI.small) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .padding(.leading, UI.gap)
        .overlay(alignment: .leading) {
            Rectangle().fill(highlight ? Color.accentColor : Color.secondary.opacity(UI.ruleOpacity)).frame(width: UI.ruleWidth)
        }
    }

    private func row(_ item: CitationFinding) -> some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            heading(item)
            HStack {
                Text(verbatim: UI.status(item)).font(.callout.weight(.medium))
                Spacer()
                if item.canPropose {
                    Toggle(UI.include, isOn: Binding(
                        get: { session.chosen.contains(item.id) },
                        set: { session.mark(item.id, included: $0, in: model) }))
                        .toggleStyle(.checkbox).disabled(!session.allows(item))
                        .accessibilityLabel(UI.include + UI.separator + UI.note(item))
                } else if !item.link.canEditNote {
                    Text(UI.locked).font(.caption).foregroundStyle(.secondary)
                }
            }
            quote(UI.before, item.link.citation.quote)
            if item.state == .possibleChange, let passage = item.passage {
                quote(UI.current, passage.text, highlight: true)
            }
        }
    }

    @ViewBuilder private func controls(_ scope: CitationPanelStamp, current: Bool) -> some View {
        HStack {
            if session.busy {
                Spacer()
                Button(UI.stop) { session.clear() }.keyboardShortcut(.cancelAction)
            } else if current && session.preview != nil {
                Button(UI.back) { session.returnToReport(model) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(UI.close) { close() }
                Button(UI.confirm) { session.confirm(model) }.keyboardShortcut(.defaultAction)
            } else {
                Button(UI.close) { close() }.keyboardShortcut(.cancelAction)
                Spacer()
                if current && session.report != nil {
                    Button(UI.again) { session.start(model) }.disabled(!scope.ready)
                    Button(UI.previewLabel(session.chosen.count)) { session.prepare(model) }
                        .keyboardShortcut(.defaultAction).disabled(session.chosen.isEmpty)
                } else {
                    Button(UI.check) { session.start(model) }.disabled(!scope.ready).keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func close() {
        session.clear()
        dismiss()
    }
}
