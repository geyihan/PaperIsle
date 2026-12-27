import SwiftUI
import IsleCore

enum WritingLayout {
    static let columnWidth: CGFloat = 870
    static let outlineSymbol = "list.bullet.indent"
    static let focusSymbol = "arrow.up.left.and.arrow.down.right"
    static let unfocusSymbol = "arrow.down.right.and.arrow.up.left"
    static let wideSymbol = "arrow.left.and.right"
    static let narrowSymbol = "arrow.right.and.line.vertical.and.arrow.left"
    static let outlineHint = "切换标题大纲 ⌥⌘T"
    static let focusHint = "切换专注写作 ⇧⌘F"
    static let inset: CGFloat = 20
    static let gap: CGFloat = 12
    static let compact: CGFloat = 6
    static let pointSize: CGFloat = 15
    static let lineSpacing: CGFloat = 4
    static let titleSize: CGFloat = 27
    static let pageMargin: CGFloat = 24
    static let liveHint = "开始写作，输入 # 加空格创建标题，或选中文字设置格式…"
    static let sourceHint = "输入 Markdown 正文…"
    static let titleHint = "输入标题"
    static let modeHint = "即时排版，编辑标记时显示原文。源码和分栏始终显示完整 Markdown。"
    static let reviewWidth: CGFloat = 346
    static let attachmentListHeight: CGFloat = 136
    static let messageLines = 2
    static let headingFont = Font.title3.weight(.medium)
    static let previewDelay: Duration = .milliseconds(160)
}

struct EditorPane: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.compactMainPane) private var compact
    @Environment(\.writingPanePlan) private var plan
    private enum InspectorSection { case document, outline, tasks }
    @UIState private var showingTasks = false
    @UIState private var information = false
    @UIState private var temporary = false
    @StateObject private var markdown: MarkdownSession
    @ObservedObject var session: EditorSession
    let active: Bool
    @UIState private var pictures = PictureSet.empty
    @UIState private var previewSource: Source?
    private var pictureRequest: PictureRequest {
        var doc = session.original
        doc.body = session.input.body
        doc.sources.removeAll { session.input.removedIDs.contains($0.id) }
        return PictureRequest(doc, in: target, pasted: session.input.pasted)
    }
    private var gallery: PictureSet { active && pictures.request == pictureRequest ? pictures : .empty }
    @UIState private var titleFocused = false
    @UIState private var reviewingFiles = false
    @FocusState private var naming: Bool

    init(session: EditorSession, active: Bool) {
        self.session = session
        self.active = active
        _markdown = StateObject(wrappedValue: MarkdownSession(restoring: session.resumePosition))
    }

    private var focused: Bool { markdown.focused }
    private var showingOutline: Bool { markdown.showingOutline }
    private var wide: Bool { markdown.wide }
    private var mode: WritingMode { markdown.mode }
    private var target: Library? { workspace.writable.first { $0.id == session.input.libraryID }?.library }
    private var heading: String {
        if session.asCopy { return "草稿另存为新笔记" }
        if session.existing { return "编辑文档" }
        return session.input.files.isEmpty ? "新建笔记" : "导入为专题"
    }
    private var busy: Bool { session.closing || workspace.inProgress || workspace.leavingEditors }
    private var placeholder: String {
        if session.attachmentCount > .zero { return "可以留空。保存后可预览原件、搜索文件名和可提取的文字。" }
        return mode == .live ? WritingLayout.liveHint : WritingLayout.sourceHint
    }

    private var outlineVisible: Bool { showingOutline && mode != .preview }
    private var panelState: WritingPanels.State {
        .init(focused: focused, split: mode == .split, inspector: information || outlineVisible)
    }
    private var splitVisible: Bool { mode == .split && plan.canSplit }
    private var usingPopover: Bool { active && !focused && plan.temporaryInspector && temporary }

    var body: some View {
        HStack(spacing: .zero) {
            VStack(alignment: .leading, spacing: WritingLayout.compact) {
                // The canvas and sheet presenters keep the same identity in every layout.
                controls
                page.frame(maxWidth: wide || mode == .split ? .infinity : WritingLayout.columnWidth)
                    .frame(maxWidth: .infinity)
                feedback
                actions
            }
            .padding(.horizontal, compact ? WritingLayout.gap : WritingLayout.inset)
            .padding(.vertical, WritingLayout.compact)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if active && plan.inspector > .zero && !focused && panelState.inspector {
                inspector.frame(width: plan.inspector)
            }
        }
        .onChange(of: panelState, initial: true) { _, value in
            session.panels.state = value
            if value.focused || !value.inspector { temporary = false }
        }
        .onChange(of: plan.temporaryInspector) { _, needed in
            if !needed { temporary = false }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.sheet)
        .disabled(busy || !active)
        .task(id: active ? pictureRequest : nil) {
            guard active else { return }
            let request = pictureRequest
            guard !request.empty else { pictures = .empty; return }
            let loaded = await PictureSet.load(request, in: target, pasted: session.input.pasted)
            if !Task.isCancelled && request == pictureRequest { pictures = loaded }
        }
        .onAppear {
            session.markdown = markdown
            titleFocused = session.input.title.isEmpty && (session.resumePosition == nil || session.input.body.isEmpty)
            focusOnActivation()
        }
        .onReceive(session.commands) { command in
            guard active, !busy else { return }
            switch command {
            case .focus: toggleFocus()
            case .outline: toggleOutline()
            case .inspector: toggleInformation()
            }
        }
        .onChange(of: active) { wasActive, nowActive in
            if wasActive {
                titleFocused = naming
                naming = false
                reviewingFiles = false
                temporary = false
            }
            if nowActive { focusOnActivation() }
        }
        .onChange(of: busy) { before, after in
            if !before && after { titleFocused = naming }
            if before && !after { restoreFocus() }
        }
        .sheet(item: $previewSource) { source in
            if let target { AttachmentSheet(library: target, source: source) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard active, !busy, !urls.isEmpty else { return false }
            append(urls)
            return true
        }
    }

    private var controls: some View {
        MarkdownControls(session: markdown, active: active && mode != .preview) { header }
    }

    private func focusOnActivation() {
        guard active, !busy else { return }
        if workspace.libraryEditor === session { focusBody() }
        else { restoreFocus() }
    }

    private func restoreFocus() {
        guard active, !busy else { return }
        DispatchQueue.main.async {
            guard workspace.activeEditor === session, workspace.panel == nil,
                  workspace.closingEditor == nil, !busy else { return }
            if titleFocused { naming = true }
            else if mode != .preview, let view = markdown.view, view.isEditable {
                view.window?.makeFirstResponder(view)
            }
        }
    }

    private func focusBody() {
        if mode == .preview { markdown.mode = .live }
        titleFocused = false
        naming = false
        restoreFocus()
    }

    private func toggleFocus() {
        if mode == .preview { markdown.mode = .live }
        markdown.focused.toggle()
        focusBody()
    }

    private var inspectorNeedsPopover: Bool {
        WritingPaneLayout(width: plan.editor + plan.sidebar + plan.inspector,
                          preferred: plan.sidebar, directory: false, inspector: true,
                          split: mode == .split, focused: false).temporaryInspector
    }

    private func toggleOutline() {
        guard workspace.canSwitchEditor else { return }
        let show = !outlineVisible || focused || (plan.temporaryInspector && !temporary)
        if mode == .preview { markdown.mode = .live }
        markdown.focused = false
        showingTasks = false
        information = false
        markdown.showingOutline = show
        temporary = show && inspectorNeedsPopover
    }

    private func toggleInformation() {
        guard workspace.canSwitchEditor else { return }
        let show = !information || focused || (plan.temporaryInspector && !temporary)
        markdown.focused = false
        markdown.showingOutline = false
        showingTasks = false
        information = show
        temporary = show && inspectorNeedsPopover
    }

    private func closeInspector() {
        temporary = false
        showingTasks = false
        information = false
        markdown.showingOutline = false
    }

    private var modeBinding: Binding<WritingMode> {
        Binding(get: { markdown.mode }, set: { value in
            guard markdown.view?.inlineTable.finish() != false, !markdown.hasPendingInput,
                  workspace.canSwitchEditor else { return }
            markdown.mode = value
        })
    }

    private var header: some View {
        HStack(spacing: WritingLayout.compact) {
            if !focused {
                if plan.editor < ReferencePolicy.compactBelow {
                    Menu {
                        modePicker.pickerStyle(.inline)
                    } label: {
                        Text(mode.label).navigationTarget()
                    }.menuStyle(.borderlessButton).fixedSize().help(WritingLayout.modeHint)
                } else {
                    modePicker.navigationSegments().fixedSize().help(WritingLayout.modeHint)
                }
                WritingOutputMenu(session: session, library: target)
                DocumentThemeMenu(model: workspace)
                IconButton(wide ? WritingLayout.narrowSymbol : WritingLayout.wideSymbol,
                           wide ? "使用舒适行宽" : "铺满写作区", active: wide) { markdown.wide.toggle() }
                    .disabled(mode == .split)
                IconButton(WritingLayout.outlineSymbol, WritingLayout.outlineHint,
                           active: outlineVisible && (plan.inspector > .zero || usingPopover)) { toggleOutline() }
                IconButton(WritingPanelStyle.inspectorIcon, WritingPanelStyle.inspectorHint,
                           active: information && (plan.inspector > .zero || usingPopover)) { toggleInformation() }
                    .popover(isPresented: Binding(get: { usingPopover }, set: { next in
                        if !next && usingPopover { closeInspector() }
                    }), arrowEdge: .bottom) {
                        inspector.frame(width: WritingPaneLayout.inspectorWidth, height: WritingPanelStyle.height)
                    }
            }
            IconButton(focused ? WritingLayout.unfocusSymbol : WritingLayout.focusSymbol,
                       WritingLayout.focusHint, active: focused) {
                if workspace.canSwitchEditor { toggleFocus() }
            }
        }
    }

    private var modePicker: some View {
        Picker("视图", selection: modeBinding) {
            ForEach(WritingMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
    }

    private var inspector: some View {
        VStack(spacing: .zero) {
            HStack {
                Picker("检查器", selection: Binding<InspectorSection>(get: {
                    outlineVisible ? .outline : (showingTasks ? .tasks : .document)
                }, set: { section in
                    let outline = section == .outline
                    guard workspace.canSwitchEditor else { return }
                    if outline && mode == .preview { markdown.mode = .live }
                    markdown.showingOutline = outline
                    information = !outline
                    showingTasks = section == .tasks
                })) {
                    Text("文档").tag(InspectorSection.document)
                    Text("大纲").tag(InspectorSection.outline)
                    Text("任务").tag(InspectorSection.tasks)
                }.navigationSegments()
                IconButton("xmark", "关闭检查器") { closeInspector() }
            }.padding(WritingLayout.gap)
            Divider()
            if outlineVisible {
                WritingOutline(text: session.input.body, markdown: markdown) {
                    if usingPopover { closeInspector() }
                }
            } else if showingTasks {
                if session.existing, let entry = workspace.materialEntry(session.key), session.acceptsCommandTarget(entry.library) {
                    DocumentTasks(model: workspace, store: workspace.plans, entry: entry, selection: {
                        guard !markdown.hasPendingInput else { throw MarkdownPolicy.composition }
                        guard mode != .preview, let view = markdown.view else { return nil }
                        return try DocumentTaskUI.selection(in: view.string, range: view.selectedRange(), entry: entry)
                    }, close: { if usingPopover { closeInspector() } })
                } else {
                    Text("保存笔记后可关联任务。").foregroundStyle(Ink.secondary).padding()
                    Spacer()
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: WritingLayout.gap) {
                        destination
                        Divider()
                        if let target {
                            EditorDetailsBar(library: target, original: session.original, rows: $session.input.attributes) {
                                try append($0, in: target)
                            }
                            .labelStyle(.titleAndIcon)
                        }
                        Divider()
                        HStack {
                            Text("资料 \(session.attachmentCount) / \(Policy.maxFiles)").font(.headline)
                            Spacer()
                            IconButton("paperclip", "添加资料") { append(FilePanels.documents()) }
                                .disabled(session.available <= .zero)
                        }
                        attachments
                        if session.existing, let shelf = workspace.writable.first(where: { session.acceptsCommandTarget($0.library) }) {
                            WritingBacklinks(shelf: shelf, documentID: session.original.id) { entry in
                                if usingPopover { closeInspector() }
                                workspace.openReference(entry)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(WritingLayout.gap)
                }
            }
        }
        .background(Ink.sidebar)
        .overlay(alignment: .leading) { Divider() }
    }

    @ViewBuilder private var destination: some View {
        if let target {
            Text(heading).font(.headline)
            if session.existing {
                Label(target.name, systemImage: "books.vertical").lineLimit(1).help(target.name)
            } else {
                Picker("保存到", selection: $session.input.libraryID) {
                    ForEach(workspace.writable) { shelf in Text(shelf.displayName).lineLimit(1).tag(shelf.id) }
                }
            }
            FolderPicker(library: target, selection: $session.input.folderID)
            TagField(text: $session.input.tags)
            MCPDestinationNotice(library: target, folderID: session.input.folderID)
            if let notice {
                Text(notice).font(.caption).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else { Text(WritingPolicy.stale.message).foregroundStyle(.red) }
    }

    private var notice: String? {
        if target?.hierarchical == true {
            if session.existing && (session.input.folderID != session.original.folderID ||
                                     session.input.title.clean != session.original.title) {
                return LibraryLayoutPrompt.moveHint
            }
            return session.input.folderID != nil || !session.input.pasted.isEmpty ? LibraryLayoutPrompt.saveHint : nil
        }
        if let note = AttachmentFormat.compatibilityNotice(for: session.input.files) { return note }
        if !session.input.attributes.isEmpty || session.input.body.contains(DocumentAddition.opening) {
            return Desktop.enrichedNotice
        }
        if session.input.folderID != nil || !session.input.pasted.isEmpty { return LibraryLayoutPrompt.legacyHint }
        if !session.input.tags.clean.isEmpty { return Desktop.organizationNotice }
        return nil
    }

    private var page: some View {
        let palette = workspace.appearance.documentTheme.palette
        let outline = RoundedRectangle(cornerRadius: DocumentMetrics.radius)
        return VStack(alignment: .leading, spacing: WritingLayout.compact) {
            TextField(WritingLayout.titleHint, text: $session.input.title)
                .focused($naming).accessibilityLabel("文档标题")
                .textFieldStyle(.plain).font(.system(size: WritingLayout.titleSize, weight: .bold))
                .foregroundStyle(Color(nsColor: palette?.heading ?? .labelColor))
                .padding(.horizontal, MarkdownLayout.inset).onSubmit { focusBody() }
            GeometryReader { geometry in
                writing.frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .padding(.horizontal, WritingLayout.pageMargin)
        .padding(.top, WritingLayout.inset)
        .padding(.bottom, WritingLayout.gap)
        .background(Color(nsColor: palette?.canvas ?? .textBackgroundColor), in: outline)
        .transformEnvironment(\.colorScheme) { scheme in
            if let palette { scheme = palette.isDark ? .dark : .light }
        }
    }

    private var writing: some View {
        HStack(spacing: .zero) {
            GeometryReader { area in
                MarkdownCanvas(text: $session.input.body, session: markdown, active: active && mode != .preview,
                               live: mode == .live, theme: workspace.appearance.documentTheme,
                               viewport: area.size, pictures: gallery)
            }
                .overlay(alignment: .topLeading) {
                    if session.input.body.isEmpty && !markdown.composing {
                        Text(placeholder).font(.system(size: WritingLayout.pointSize))
                            .foregroundStyle(Color(nsColor: workspace.appearance.documentTheme.palette?.secondary ?? .placeholderTextColor))
                            .padding(MarkdownLayout.inset).allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(width: mode == .preview ? .zero : nil)
                .opacity(mode == .preview ? 0 : 1).clipped()
                .accessibilityHidden(mode == .preview).allowsHitTesting(mode != .preview)
            if splitVisible { Divider().padding(.horizontal, WritingLayout.gap) }
            if splitVisible || mode == .preview {
                WritingPreview(text: session.input.body, live: mode == .split,
                               theme: workspace.appearance.documentTheme, serif: workspace.serif, pictures: gallery)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var attachments: some View {
        VStack(alignment: .leading, spacing: WritingLayout.gap) {
            ForEach(session.original.sources) { storedAttachment($0) }
            ForEach(session.input.files, id: \.self) { file in
                Button {
                    session.input.files.removeAll { $0 == file }
                } label: {
                    Label(file.lastPathComponent, systemImage: "xmark.circle").lineLimit(1).navigationTarget()
                }.buttonStyle(.plain).help("移除此待导入文件")
            }
        }.font(.callout)
    }

    private func storedAttachment(_ source: Source) -> some View {
        let removed = session.input.removedIDs.contains(source.id)
        return HStack(spacing: WritingLayout.compact) {
            Button { previewSource = source } label: {
                Label { Text(source.name).strikethrough(removed).lineLimit(1) } icon: {
                    Image(systemName: source.attachmentKind.symbol)
                }
            }.foregroundStyle(removed ? Ink.secondary : Ink.accent).help("预览已保存的原件")
            Button {
                if removed { session.input.removedIDs.remove(source.id) }
                else if let path = NoteImage.path(for: source), NoteImage.used(path, in: session.input.body) {
                    workspace.notify(NoteImage.inUse.localizedDescription)
                } else { session.input.removedIDs.insert(source.id) }
            } label: { Image(systemName: removed ? "arrow.uturn.backward.circle" : "xmark.circle").navigationTarget() }
                .disabled(removed && session.available <= 0)
                .help(removed ? "撤销移除" : "保存时从文档移除")
                .accessibilityLabel((removed ? "撤销移除" : "移除") + source.name)
        }.buttonStyle(.plain)
    }

    private var problem: String? {
        if !session.error.isEmpty { return session.error }
        if !session.draftIssue.isEmpty { return "\(WritingPolicy.notStaged) · \(session.draftIssue)" }
        if session.sourceChanged {
            return target?.markdownNative == true ? MarkdownWatchPolicy.conflict : WritingPolicy.stale.message
        }
        if let issue = AttributeDraft.issue(session.input.attributes) { return "打开“属性”修正。\(issue)" }
        if session.input.title.clean.count > Policy.maxName { return "标题最多 \(Policy.maxName) 个字符。" }
        if target == nil { return WritingPolicy.stale.message }
        return nil
    }

    @ViewBuilder private var feedback: some View {
        if session.canSaveAsNewDraft {
            HStack(spacing: WritingLayout.gap) {
                VStack(alignment: .leading) {
                    let reason = problem ?? WritingPolicy.stale.message
                    Text(reason).foregroundStyle(.red).textSelection(.enabled).help(reason)
                    Text(WritingPolicy.copyNotice).foregroundStyle(.secondary)
                }.font(.callout)
                Spacer()
                Button(WritingPolicy.copyAction) { Task { await session.saveAsNewDraft() } }
                    .disabled(session.pendingInput)
            }
        } else if let problem {
            Text(problem).font(.callout).foregroundStyle(.red).lineLimit(WritingLayout.messageLines)
                .textSelection(.enabled).help(problem)
        }
        if session.input.needsAttachmentReview {
            HStack {
                Text(WritingPolicy.recoveredAttachments).font(.callout).foregroundStyle(Ink.accent)
                Button("核对附件…") { reviewingFiles = true }.popover(isPresented: $reviewingFiles) { fileReminder }
            }
        } else if !session.input.removedIDs.isEmpty {
            Text(session.attachmentCount == 0 && session.input.body.clean.isEmpty ? "移除全部资料后，需要填写正文才能保存。" :
                "保存后移除 \(session.input.removedIDs.count) 份资料，导入前的文件不变。点击回转箭头可撤销。")
                .font(.caption).foregroundStyle(Ink.accent)
        }
    }

    private var fileReminder: some View {
        VStack(alignment: .leading, spacing: WritingLayout.gap) {
            Text("上次未保存的资料变动").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: WritingLayout.compact) {
                    if !session.input.pendingFiles.isEmpty {
                        Text("待添加　" + session.input.pendingFiles.joined(separator: LibraryTags.separator))
                    }
                    if !session.input.pendingRemovals.isEmpty {
                        Text("待移除　" + session.input.pendingRemovals.joined(separator: LibraryTags.separator))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: WritingLayout.attachmentListHeight)
            Text("这里只保留了名称。确认后可在编辑器中重新添加或移除资料。").foregroundStyle(.secondary)
            Button("已核对，清除提醒") {
                reviewingFiles = false
                session.input.pendingFiles = []
                session.input.pendingRemovals = []
            }
        }.padding(WritingLayout.inset).frame(width: WritingLayout.reviewWidth)
    }

    private var savePath: String {
        guard let target else { return heading }
        guard let folder = session.input.folderID else { return target.name }
        let location = workspace.indexes[target.id]?.compactPath(to: folder)
        let path = location.flatMap { $0.isEmpty ? nil : $0 } ?? target.folderPath(folder)
        return target.name + QuickOpenPolicy.breadcrumb + path
    }

    private var actions: some View {
        HStack(spacing: WritingLayout.compact) {
            if !focused {
                Button { toggleInformation() } label: {
                    Label(savePath, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).navigationTarget()
                }.buttonStyle(.plain).help(savePath + " · " + WritingPanelStyle.inspectorHint)
                Button { append(FilePanels.documents()) } label: {
                    Label(String(session.attachmentCount), systemImage: "paperclip").navigationTarget()
                }.buttonStyle(.plain).disabled(session.available <= 0)
                    .accessibilityLabel("添加资料，已有 \(session.attachmentCount) 份").help(AttachmentFormat.supported)
            }
            if mode == .split && !splitVisible {
                Text("预览已收起").font(.caption).foregroundStyle(Ink.accent).help("加宽窗口或关闭参考栏可恢复分栏预览")
            } else if session.draftIssue.isEmpty {
                Text(session.draftStatus).font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                    .help("暂停输入后自动写入本机草稿箱，正式保存后清除对应草稿。")
            }
            Spacer(minLength: .zero)
            if !focused, let target, plan.editor >= ReferencePolicy.compactBelow {
                MCPDestinationNotice(library: target, folderID: session.input.folderID)
            }
            let count = session.input.body.count
            Text("\(count) / \(Policy.maxNote)").font(.caption.monospacedDigit())
                .foregroundStyle(count > Policy.maxNote ? Color.red : Ink.secondary)
                .help("Markdown 原文字符数，包含格式标记")
            if busy { ProgressView().controlSize(.small) }
            if !focused {
                Button(TabPolicy.draftClose) { finish(.keep) }.disabled(!session.canKeep).fixedSize()
                    .help(WritingPolicy.newAttachment)
            }
            Button("保存") { finish(.save) }.themedPrimary().fixedSize().layoutPriority(1)
                .keyboardShortcut(active ? KeyboardShortcut(KeyEquivalent(Character(TabPolicy.saveKey))) : nil)
                .disabled(!session.ready || target == nil)
        }
    }

    private func finish(_ action: EditorSession.Action) {
        guard active, workspace.activeEditor === session else { return }
        Task { await session.finish(action) }
    }

    private func append(_ addition: DocumentAddition, in library: Library) throws {
        guard !markdown.hasPendingInput else { throw MarkdownPolicy.composition }
        if case .personal(let pattern) = addition {
            var state = session.input
            let input = Document(title: state.title, body: state.body, tags: try LibraryTags.parse(state.tags),
                                 attributes: try AttributeDraft.fields(state.attributes))
            let output = try pattern.applying(to: input)
            state.title = output.title
            state.body = output.body
            state.tags = output.tags.joined(separator: LibraryTags.separator)
            state.attributes = AttributeDraft.rows(output.attributes)
            session.input = state
        } else {
            session.input.body = try addition.appending(to: session.input.body, from: session.original, in: library)
        }
        if mode == .preview { markdown.mode = .live }
    }

    private func append(_ urls: [URL]) {
        guard !urls.isEmpty, !busy else { return }
        guard urls.count <= Policy.maxBatchFiles else { session.error = "一次选择的文件过多。"; return }
        var seen = Set(session.input.files)
        let selection = urls.filter { seen.insert($0).inserted }
        guard selection.count <= session.available, selection.allSatisfy({
            $0.isFileURL && !$0.hasDirectoryPath && Policy.extensions.contains($0.pathExtension.lowercased())
        }) else { session.error = AttachmentFormat.supported + "每篇最多 \(Policy.maxFiles) 份。"; return }
        session.input.files += selection
        if session.input.title.clean.isEmpty {
            session.input.title = selection.first?.deletingPathExtension().lastPathComponent ?? ""
        }
    }
}

/// Keep parsing off the input path during continuous typing. Each preview is
/// derived solely from the unsaved Markdown, with no URL fetching or script execution.
struct WritingPreview: View {
    let text: String
    let live: Bool
    var theme: DocumentTheme = .standard
    var serif = false
    var pictures = PictureSet.empty
    @UIState private var blocks = [MarkdownPreviewBlock]()

    var body: some View {
        let palette = theme.palette
        ScrollView {
            LazyVStack(alignment: .leading, spacing: WritingLayout.gap) {
                if text.clean.isEmpty {
                    Text("暂无正文").foregroundStyle(palette.map { Color(nsColor: $0.secondary) } ?? .secondary)
                }
                ForEach(blocks) { section in
                    if let table = section.table {
                        MarkdownGridPreview(table: table, palette: palette)
                    } else if let block = section.paragraph {
                        if block.role == .body, let path = NoteImage.destination(block.text), let image = pictures.images[path] {
                            Image(nsImage: image).resizable().scaledToFit()
                                .frame(maxWidth: min(PictureLayout.width,
                                    NoteImage.displayWidth(in: block.text).map { CGFloat($0) } ?? image.size.width),
                                       maxHeight: PictureLayout.height)
                                .accessibilityLabel(NoteImage.label)
                        } else { prose(block, palette: palette) }
                    }
                }
            }.padding(.vertical, WritingLayout.compact).textSelection(.enabled)
                .padding(.horizontal, palette == nil ? .zero : DocumentMetrics.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(palette.map { Color(nsColor: $0.canvas) } ?? .clear)
        .transformEnvironment(\.colorScheme) { scheme in
            if let palette { scheme = palette.isDark ? .dark : .light }
        }
        .task(id: text) {
            if live { try? await Task.sleep(for: WritingLayout.previewDelay) }
            guard !Task.isCancelled else { return }
            let next = await Task.detached(priority: .userInitiated) { [text] in MarkdownPreviewBlock.parse(text) }.value
            if !Task.isCancelled { blocks = next }
        }
    }

    @ViewBuilder private func prose(_ block: Paragraph, palette: DocumentPalette?) -> some View {
        if block.role == .code {
            WritingCodePreview(block: block, palette: palette)
        } else if LiveMarkdown.isRule(block.text[...]) {
            Divider()
        } else if let palette {
            ThemedWritingBlock(block: block, palette: palette, serif: serif)
        } else if let quoted = block.blockQuote {
            Text(quoted.writingText).foregroundStyle(Ink.secondary)
                .padding(.leading, WritingLayout.gap)
                .overlay(alignment: .leading) { Divider() }
        } else {
            Text(block.writingText)
                .font(block.role == .heading ? WritingLayout.headingFont : .system(size: WritingLayout.pointSize))
                .lineSpacing(WritingLayout.lineSpacing)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
