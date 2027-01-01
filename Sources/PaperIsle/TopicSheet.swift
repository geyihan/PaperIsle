import SwiftUI
import IsleCore

enum TopicUI {
    static let panelID = "topic", entry = "整理专题…"
    static let selectionHint = "在同一知识库选择 \(TopicPolicy.minDocuments) 至 \(TopicPolicy.maxDocuments) 篇文档"
    static let title = "AI 整理专题", review = "核对专题", close = "关闭", stop = "取消生成"
    static let mode = "查看方式", preview = "摘录预览", request = "发送文本", result = "要点与引用", markdown = "Markdown"
    static let focus = "整理重点", placeholder = "可选，例如比较不同方案的适用条件"
    static let notes = "有可读原件时也摘录正文"
    static let notesHelp = "默认优先摘录原件。勾选后，每篇先取一行正文，再摘录原件。没有可读原件时只取正文。"
    static let noteSource = "笔记正文", prepare = "正在提取摘录…", send = "确认并生成", busy = "正在整理…"
    static let limit = "每篇最多 \(TopicPolicy.excerptsPerDocument) 条，每条最多 \(Policy.excerptLength) 字。"
    static let privacy = "确认后，Codex CLI 会将整理重点和摘录发给模型，可能联网并消耗额度。此操作独立于 MCP 授权。"
    static let warning = "编号已核对，结论仍需对照原文。点按编号可查看生成时的原文。"
    static let back = "返回调整", backHelp = "放弃本次结果，保留整理重点和选中范围。"
    static let copy = "复制 Markdown", save = "另存为…", note = "转为笔记…"
    static let copied = "已复制 Markdown", saved = "已保存 Markdown", copyError = Problem("无法写入剪贴板。")
    static let noteError = Problem("个人知识库暂不可用，可复制或另存 Markdown。")
    static let noteHelp = "在个人知识库打开新笔记，核对内容、保存位置和 MCP 可见范围。"
    static let original = "原文快照", reference = "原文引用", done = "完成", separator = " · "
    static let size = CGSize(width: 804, height: 528), detailSize = CGSize(width: 560, height: 324)
    static let margin: CGFloat = 20, gap: CGFloat = 12, inset: CGFloat = 8, tight: CGFloat = 5
    static let column: CGFloat = 226, pickerWidth: CGFloat = 204, chip: CGFloat = 46
    static let originalUnavailable = "无法定位这一条原文，请重新选择文档。"
    static let titleLines = 2, snippetLines = 3
    static let originalInset = NSSize(width: .zero, height: inset)
    static func count(_ value: Int, _ total: Int) -> String { "\(value) / \(total)" }
    static func documents(_ count: Int) -> String { "已选 \(count) 篇" }
    static func excerpts(_ count: Int) -> String { "\(count) 条摘录" }
    static func marker(_ id: Int) -> String { TopicPolicy.markerStart + String(id) + TopicPolicy.markerEnd }
    static func document(_ index: Int, _ title: String) -> String { "\(index + TopicPolicy.first). \(title)" }
}

private extension TopicExcerpt {
    var attribution: String { (sourceName ?? TopicUI.noteSource) + TopicUI.separator + locator }
}

struct TopicSheet: View {
    private typealias UI = TopicUI
    @ObservedObject private var model: Workspace
    @StateObject private var session: TopicSession
    @UIState private var raw = false
    @UIState private var original: TopicExcerpt?

    init(model: Workspace, selection: TopicSelection) {
        self.init(model: model, session: TopicSession(selection: selection) { model.shelves })
    }

    init(model: Workspace, session: TopicSession) {
        self.model = model
        _session = StateObject(wrappedValue: session)
    }

    var body: some View {
        VStack(spacing: .zero) {
            header
            Divider()
            if session.report == nil { options; Divider() }
            if let preview = session.preview, raw {
                ScrollView {
                    Text(verbatim: session.report?.markdown ?? preview.prompt)
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(UI.margin)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report = session.report {
                result(report)
            } else {
                HStack(spacing: .zero) {
                    selection
                    Divider()
                    excerpts
                }
            }
            Divider()
            footer
        }
        .frame(width: UI.size.width, height: UI.size.height)
        .foregroundStyle(Ink.primary)
        .task(id: session.revision) { await session.prepare() }
        .onChange(of: session.report != nil) { raw = false }
        .onDisappear { session.cancel() }
        .interactiveDismissDisabled(session.activity != nil)
        .sheet(item: $original) { item in
            originalSheet(item).paperPanel(model.appearance.style)
        }
    }

    private var header: some View {
        let reviewing = session.report != nil
        return HStack(spacing: UI.gap) {
            Text(reviewing ? UI.review : UI.title).font(.title3.bold())
            if let preview = session.preview {
                Text(UI.documents(session.ids.count) + UI.separator + UI.excerpts(preview.excerpts.count))
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
            Spacer()
            Picker(UI.mode, selection: $raw) {
                Text(reviewing ? UI.result : UI.preview).tag(false)
                Text(reviewing ? UI.markdown : UI.request).tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: UI.pickerWidth)
                .disabled(session.preview == nil)
            if session.activity == .generating {
                Button(UI.stop) { session.cancel() }.keyboardShortcut(.cancelAction)
            } else {
                Button(UI.close) { model.panel = nil }.keyboardShortcut(.cancelAction)
                    .disabled(session.activity != nil)
            }
        }.padding(.horizontal, UI.margin).frame(height: PaperLayout.barHeight)
    }

    private var options: some View {
        HStack(spacing: UI.gap) {
            Text(UI.focus).fontWeight(.medium)
            TextField(UI.placeholder, text: Binding(get: { session.focus }, set: { session.setFocus($0) }))
                .textFieldStyle(.roundedBorder)
            Text(UI.count(session.focus.count, TopicPolicy.maxFocus))
                .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
            Toggle(UI.notes, isOn: Binding(get: { session.includeNotes }, set: { session.setIncludeNotes($0) }))
                .help(UI.notesHelp)
        }.font(.callout).padding(.horizontal, UI.margin).padding(.vertical, UI.gap)
            .disabled(session.activity != nil)
    }

    private var selection: some View {
        let included = session.selection.documents.filter { session.ids.contains($0.id) }
        return ScrollView {
            VStack(alignment: .leading, spacing: UI.gap) {
                Text(verbatim: session.selection.shelf.displayName)
                    .font(.headline).lineLimit(UI.titleLines)
                ForEach(session.selection.documents, id: \.id) { doc in
                    Toggle(isOn: Binding(get: { session.ids.contains(doc.id) },
                                         set: { session.select(doc.id, enabled: $0) })) {
                        let index = included.firstIndex { $0.id == doc.id }
                        Text(verbatim: index.map { UI.document($0, doc.title) } ?? doc.title)
                            .lineLimit(UI.titleLines)
                    }.help(doc.title)
                }
                Divider()
                Text(UI.limit).font(.callout).foregroundStyle(Ink.secondary)
                Text(UI.notesHelp).font(.callout).foregroundStyle(Ink.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(UI.margin)
        }.frame(width: UI.column).background(Ink.sidebar).disabled(session.activity != nil)
    }

    private var excerpts: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: UI.gap) {
                if let preview = session.preview {
                    ForEach(preview.excerpts) { item in
                        if item.id != preview.excerpts.first?.id { Divider() }
                        label(item)
                        Text(verbatim: item.text).textSelection(.enabled)
                    }
                } else {
                    Text(session.issue ?? UI.prepare).foregroundStyle(Ink.secondary)
                }
            }.padding(UI.margin)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func label(_ item: TopicExcerpt) -> some View {
        VStack(alignment: .leading, spacing: UI.tight) {
            Text(verbatim: UI.marker(item.id) + item.title).font(.headline).foregroundStyle(Ink.accent)
            Text(verbatim: item.attribution).font(.callout).foregroundStyle(Ink.secondary)
        }
    }

    private func result(_ report: TopicReport) -> some View {
        HStack(spacing: .zero) {
            ScrollView {
                VStack(alignment: .leading, spacing: UI.gap) {
                    Text(verbatim: report.title).font(.title2.bold()).textSelection(.enabled)
                    ForEach(report.points.indices, id: \.self) { index in
                        let point = report.points[index]
                        Divider()
                        Text(verbatim: point.text).textSelection(.enabled)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: UI.chip))], alignment: .leading) {
                            ForEach(point.citations, id: \.self) { id in
                                if let item = report.citations.first(where: { $0.id == id }) {
                                    Button(UI.marker(id)) { original = item }
                                        .foregroundStyle(Ink.accent).help(item.title + UI.separator + item.attribution)
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(UI.margin)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: UI.gap) {
                    Text(UI.reference).font(.headline)
                    ForEach(report.citations) { item in
                        Divider()
                        Button { original = item } label: {
                            VStack(alignment: .leading, spacing: UI.inset) {
                                label(item)
                                Text(verbatim: item.text).font(.callout).lineLimit(UI.snippetLines)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(UI.margin)
            }.frame(width: UI.column + UI.margin).background(Ink.sidebar)
        }
    }

    private func originalSheet(_ item: TopicExcerpt) -> some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            HStack {
                Text(UI.original).font(.headline)
                Spacer()
                Button(UI.done) { original = nil }.keyboardShortcut(.cancelAction)
            }
            label(item)
            Divider()
            if let text = try? session.original(for: item) {
                TopicSourceText(text: text).id(item.id)
            } else {
                Text(UI.originalUnavailable)
            }
        }.padding(UI.margin).frame(width: UI.detailSize.width, height: UI.detailSize.height)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: UI.inset) {
            Text(session.report == nil ? UI.privacy : UI.warning).foregroundStyle(Ink.secondary)
            HStack(spacing: UI.gap) {
                if session.report != nil {
                    Button(UI.back) { session.adjust() }.help(UI.backHelp)
                }
                if let issue = session.issue, session.preview != nil {
                    Text(issue).foregroundStyle(.red).lineLimit(UI.titleLines).help(issue)
                } else if let notice = session.notice {
                    Text(notice).foregroundStyle(Ink.accent)
                }
                Spacer()
                if session.activity != nil { ProgressView().controlSize(.small) }
                if let report = session.report {
                    Button(UI.copy, action: copy)
                    Button(UI.save) { save(report) }
                    Button(UI.note, action: note).themedPrimary().help(UI.noteHelp)
                        .disabled(model.inProgress || !model.writable.contains { $0.mode == .local })
                } else {
                    Button(session.activity == nil ? UI.send : UI.busy) { session.generate() }
                        .themedPrimary().disabled(session.preview == nil)
                }
            }.disabled(session.activity != nil)
        }.font(.callout).padding(.horizontal, UI.margin).padding(.vertical, UI.gap)
    }

    private func copy() {
        session.output { report in
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(report.markdown, forType: .string) else { throw UI.copyError }
            return UI.copied
        }
    }

    private func save(_ report: TopicReport) {
        guard let file = MarkdownExport.destination(named: MarkdownExport.filename(report.title)) else { return }
        session.output { current in
            let protected = model.shelves.map(\.library.root) + [Desktop.home]
            try await TopicSession.background {
                try MarkdownExport.report.write(current.markdown, to: file, excluding: protected)
            }
            return UI.saved
        }
    }

    private func note() {
        session.output { report in
            guard !model.inProgress, let personal = model.writable.first(where: { $0.mode == .local }) else {
                throw UI.noteError
            }
            model.openEditor(personal.library, try report.draft(), [])
            return nil
        }
    }
}

/// A citation may be a full PDF page or a very long line. Use a native,
/// selectable text viewport instead of sizing a SwiftUI Text to the whole page.
private struct TopicSourceText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        scroll.drawsBackground = false
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.textContainerInset = TopicUI.originalInset
        view.font = .preferredFont(forTextStyle: .body)
        view.textColor = .labelColor
        view.layoutManager?.allowsNonContiguousLayout = true
        view.string = text
        view.scrollToBeginningOfDocument(nil)
        return scroll
    }

    // The parent creates a new view for each immutable citation ID.
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
