import SwiftUI
import IsleCore

struct Reader: View {
    private enum SelectionLayout {
        static let horizontal: CGFloat = 12
        static let vertical: CGFloat = 7
    }
    @ObservedObject var model: Workspace
    let entry: Entry
    private let tabID: UUID?
    private var isCurrentReader: Bool {
        model.tabState.permitsReading(entry, from: tabID, selected: model.selected,
                                      browsing: model.browsing, in: model.shelves)
    }
    @StateObject private var session: ReadingSession
    @ObservedObject private var clippings: ClippingStore
    @UIState private var materialAnchor: Clipping?
    @UIState private var previewSource: Source?
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    @UIState private var recognized: OCRFocus?
    @UIState private var recognitionJump = UUID()
    private var recognitionTarget: OCRFocus? {
        OCRFocus(tabID == nil ? model.searchHit(for: entry.id) : nil, entry: entry, index: model.recognition.index)
    }
    private var result: (OCRFocus, OCRItem, OCRRecord)? {
        guard let recognized, let source = entry.doc.sources.first(where: { $0.id == recognized.sourceID }),
              source.digest == recognized.digest, let record = model.recognition.index[source],
              !record.pages.isEmpty else { return nil }
        return (recognized, OCRItem(entry: entry, source: source), record)
    }
    @Environment(\.colorScheme) private var colorScheme
    private var searchTarget: ReadingSearchTarget? {
        ReadingSearchTarget(tabID == nil ? model.searchHit(for: entry.id) : nil, in: entry)
    }

    init(model: Workspace, entry: Entry, tabID: UUID? = nil) {
        self.model = model
        self.tabID = tabID
        self.clippings = model.clippings
        self.entry = entry
        _session = StateObject(wrappedValue: ReadingSession(entry: entry, history: model.readingHistory,
            target: ReadingSearchTarget(tabID == nil ? model.searchHit(for: entry.id) : nil, in: entry)))
    }

    var body: some View {
        Group {
            if let (target, item, record) = result {
                recognizedText(target, item: item, record: record)
            } else {
                article
            }
        }
        .sheet(item: $previewSource) { source in AttachmentSheet(library: entry.library, source: source) }
        .sheet(item: $session.writing) { selection in
            AppleWritingSheet(context: .reading, text: selection.text, isCurrent: {
                guard session.writing?.id == selection.id,
                      let current = writingSelection(page: selection.revision, range: selection.range) else { return false }
                return selection.text.utf8.elementsEqual(current.text.utf8)
            })
        }
        .onChange(of: appleWritingEnabled) { _, enabled in
            if !enabled { session.writing = nil }
        }
        .onChange(of: recognitionTarget, initial: true) { prior, target in
            if let target { recognized = target }
            else if prior != nil { recognized = nil }
        }
        .onReceive(model.readingActions) { action in
            guard model.panel == nil, previewSource == nil, session.writing == nil, isCurrentReader else { return }
            if action == .searchResult, let target = recognitionTarget {
                recognitionJump = UUID()
                recognized = target
                return
            }
            if result != nil {
                guard action == .outline || action == .searchResult else { return }
                recognized = nil
            }
            session.perform(action, target: searchTarget)
        }
        .onReceive(model.captureSelection) { _ in
            guard session.writing == nil, previewSource == nil, model.panel == nil, isCurrentReader else { return }
            guard result == nil else { model.notify("识别结果可复制，摘录需在原文中选取。"); return }
            guard let range = session.selectedText else { model.notify("先在正文或原文中选取文字"); return }
            capture(range)
        }
        .onChange(of: searchTarget) { _, target in
            if target != nil { recognized = nil }
            session.fromList(target)
        }
        .onChange(of: model.clippingTarget, initial: true) { _, target in
            guard tabID == nil, let target, target.revision.key == entry.id else { return }
            recognized = nil
            session.reveal(target)
            model.clippingTarget = nil
        }
        .popover(isPresented: $session.showingOutline, attachmentAnchor: .point(.top), arrowEdge: .top) {
            ReadingOutline(session: session)
        }
    }

    private func recognizedText(_ target: OCRFocus, item: OCRItem, record: OCRRecord) -> some View {
        VStack(spacing: OCRLayout.gap) {
            HStack {
                Button { recognized = nil; session.open(nil) } label: { Label("返回文档", systemImage: "chevron.left") }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                Text(verbatim: item.source.name).lineLimit(1).truncationMode(.middle).help(item.source.name)
                Spacer(minLength: .zero)
                Button("识别管理…") { model.panel = .recognition(.original(entry.id, item.source.id)) }
            }
            Divider()
            OCRInspector(item: item, record: record, target: target, actions: model)
                .id(target).id(model.recognition.generation).id(recognitionJump)
            Text("本机识别文字可能有误，可对照原页核实。").font(.caption).foregroundStyle(Ink.secondary)
        }.padding(OCRLayout.margin)
    }

    private var article: some View {
        let page = session.page
        let items = clippings.items.compactMap { saved -> Clipping? in
            let item = clippings.target(saved)
            return item.key == entry.id && item.sourceID == page.sourceID ? item : nil
        }
        return VStack(spacing: 0) {
            if let source = session.source { sourceBar(source); Divider() }
            if session.finding { FindBar(session: session); Divider() }
            if let source = session.source, source.attachmentKind == .image, !session.finding {
                AttachmentPreview(library: entry.library, source: source).id(source.id)
            } else {
                pageText
            }
            if let percent = session.progress {
                GeometryReader { box in
                    Rectangle().fill(Ink.accent.opacity(0.7)).frame(width: box.size.width * CGFloat(percent) / 100)
                }.frame(height: 2).accessibilityLabel("阅读进度 \(percent)%")
            }
        }
        .task(id: MarkRequest(page: page.id, items: items)) {
            let worker = Task.detached(priority: .userInitiated) {
                ClippingAnchor.locateAll(items, entry: entry, page: page)
            }
            let marks = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            if !Task.isCancelled, page.id == session.page.id { session.markedText = marks }
        }
    }

    private var pageText: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let contents = PaperReading.showsOutline(style: model.appearance.style, width: width,
                enabled: model.appearance.outline, count: session.page.outline.count)
            HStack(spacing: .zero) {
                readingSurface
                if contents { PaperOutline(session: session).id(session.page.id) }
            }
            .frame(width: contents ? min(width, PaperReading.spread) : width, height: proxy.size.height)
            .frame(maxWidth: .infinity)
        }
    }

    private var readingSurface: some View {
        let actions = tabID == nil && model.focus && model.appearance.style == .plain && session.page.sourceID == nil
        let page = session.page.id
        let format = ReadingFormat(size: model.local.size, serif: model.serif,
                                   focus: model.focus, dark: colorScheme == .dark, style: model.appearance.style,
                                   hasActions: actions, theme: model.appearance.documentTheme)
        var text = ReadingText(session: session, format: format,
                               action: { follow($0) }, capture: { capture($0) },
                               planSelection: { addToPlan($0) },
                               articleActions: actions ? PaperArticleActions(model: model, entry: entry) : nil)
        text.associate = { selection in
            guard result == nil, model.panel == nil, isCurrentReader, page == session.page.id else { return }
            do {
                materialAnchor = try ClippingAnchor.capture(entry: entry, page: session.page, selection: selection)
                model.plans.reload()
            } catch { model.notify(error.localizedDescription) }
        }
        if model.omniEnabled {
            text.createTask = { createTask($0) }
        }
        if appleWritingEnabled {
            text.writing = { openWriting(page: $0, range: $1) }
        }
        return text
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottomTrailing) {
                selectionActions(page: page)
            }
            .popover(item: $materialAnchor) { clip in
                DocumentTaskPicker(model: model, store: model.plans, entry: entry, anchor: clip) { materialAnchor = nil }
            }
    }

    @ViewBuilder
    private func selectionActions(page: UUID) -> some View {
        if let range = session.selectedText {
            HStack(spacing: MistLayout.gap) {
                if appleWritingEnabled {
                    Button { openWriting(page: page, range: range) } label: {
                        Label(AppleWritingUI.title, systemImage: AppleWritingUI.symbol)
                            .padding(.horizontal, SelectionLayout.horizontal)
                            .padding(.vertical, SelectionLayout.vertical)
                    }.mistCapsule()
                }
                Button { capture(range) } label: {
                    Label("摘录　⇧⌘H", systemImage: "highlighter")
                        .padding(.horizontal, SelectionLayout.horizontal)
                        .padding(.vertical, SelectionLayout.vertical)
                }.mistCapsule()
            }.buttonStyle(.plain).foregroundStyle(Ink.accent).padding(MistLayout.toolbarInset)
        }
    }

    private struct MarkRequest: Equatable {
        let page: UUID
        let items: [Clipping]
    }

    private func writingSelection(page: UUID, range: NSRange) -> WritingTextSelection? {
        guard appleWritingEnabled, result == nil, previewSource == nil, model.panel == nil, isCurrentReader else { return nil }
        return session.selectionSource?.writingSelection(page: page, range: range)
    }

    private func openWriting(page: UUID, range: NSRange) {
        guard appleWritingEnabled, !model.inProgress, session.writing == nil else { return }
        guard let selection = writingSelection(page: page, range: range) else {
            model.notify(AppleWritingUI.stale.message)
            return
        }
        model.writingReader = session
        session.writing = selection
    }

    private func addToPlan(_ selection: NSRange) {
        guard result == nil, model.panel == nil, isCurrentReader else { return }
        do {
            let clip = try ClippingAnchor.capture(entry: entry, page: session.page, selection: selection)
            model.planDocument(entry, anchor: clip)
        } catch { model.notify(error.localizedDescription) }
    }

    private func createTask(_ selection: NSRange) {
        guard result == nil, model.panel == nil, isCurrentReader else { return }
        do {
            let anchor = try ClippingAnchor.capture(entry: entry, page: session.page, selection: selection)
            model.showTaskLinks(entry, anchor: anchor)
        } catch { model.notify(error.localizedDescription) }
    }

    private func capture(_ selection: NSRange) {
        guard model.panel == nil, isCurrentReader else { return }
        do {
            let item = try ClippingAnchor.capture(entry: entry, page: session.page, selection: selection)
            let duplicate = clippings.matching(item)
            // Bind the context to the exact page the user selected. Do not
            // rebuild it from a possibly newer mount when the note is saved.
            let context = duplicate == nil
                ? try? ClippingLocation(item, in: entry, page: session.page, method: .captured) : nil
            model.panel = .capture(duplicate ?? item, existing: duplicate != nil, context: context)
        } catch { model.notify(error.localizedDescription) }
    }

    private func sourceBar(_ source: Source) -> some View {
        HStack(spacing: 9) {
            Button { session.open(nil) } label: { Label("专题", systemImage: "chevron.left") }
                .help("返回专题概览").foregroundStyle(Ink.accent).fixedSize()
            Divider().frame(height: 12)
            Text(source.name).lineLimit(1).truncationMode(.middle).help(source.name)
            Spacer(minLength: 0)
            if let locator = session.matchedLocation ?? session.locator {
                let indicator = session.clippingRange == nil ? "匹配 · " : "摘录 · "
                let title = session.matchedLocation == nil ? locator : indicator + locator
                Button(title) { model.panel = .source(entry, source, locator) }.fixedSize().help("查看当前行或页")
            }
            if source.supportsRecognition {
                let target = OCRFocus(source: source, index: model.recognition.index)
                Button(target == nil ? "识别文字…" : "查看识别文字") {
                    if let target { recognized = target }
                    else { model.panel = .recognition(.original(entry.id, source.id)) }
                }.fixedSize().foregroundStyle(Ink.accent)
            }
            Button { previewSource = source } label: { Label("预览原件", systemImage: "eye") }
                .foregroundStyle(Ink.accent).fixedSize().help("用系统快速查看预览原件")
            if !source.segments.isEmpty {
                IconButton("doc.text.magnifyingglass", "查看原件与定位") { model.panel = .source(entry, source, "") }
            }
        }.buttonStyle(.plain).padding(.horizontal, 16).frame(height: 36)
            .font(.callout).foregroundStyle(Ink.secondary)
    }

    private func follow(_ link: ReadingLink) {
        guard isCurrentReader else { return }
        switch link {
        case let .document(key): model.navigate(key)
        case let .original(id): session.open(id)
        case let .preview(id): previewSource = entry.doc.sources.first { $0.id == id }
        case let .excerpt(id, locator):
            guard let source = entry.doc.sources.first(where: { $0.id == id }) else { return }
            model.panel = .source(entry, source, locator)
        case .edit:
            if entry.mode.writable { model.editCurrentArticle(entry) }
        case .summary:
            if entry.mode.writable { model.panel = .summary(entry) }
        }
    }
}

struct FindBar: View {
    @ObservedObject var session: ReadingSession
    var reference: ReferenceFocus? = nil
    @FocusState private var active: Bool
    private var result: String {
        if session.findText.clean.isEmpty { return "" }
        if ReadingPolicy.query(session.findText).isEmpty { return "输入无效" }
        if session.matches.ranges.isEmpty { return "未找到" }
        return "\(session.selection + 1) / \(session.matches.ranges.count)" + (session.matches.truncated ? "+" : "")
    }
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").padding(.trailing, 4)
            TextField("在当前正文中查找", text: $session.findText)
                .focused($active).textFieldStyle(.plain)
                .onChange(of: session.findText) { _, value in
                    if value.count > Policy.maxQuery { session.findText = String(value.prefix(Policy.maxQuery)); return }
                    session.search(value)
                }
                .onSubmit { session.perform(.next) }
                .onExitCommand { session.dismissFind() }
            Text(result).font(.callout.monospacedDigit()).fixedSize().padding(.horizontal, 4)
            IconButton("chevron.up", "上一处 ⇧⌘G") { session.perform(.previous) }.disabled(session.match == nil)
            IconButton("chevron.down", "下一处 ⌘G") { session.perform(.next) }.disabled(session.match == nil)
            IconButton("xmark", "关闭查找 Esc") { session.dismissFind() }
        }.foregroundStyle(Ink.secondary).padding(.horizontal, 16).frame(height: 38)
            .onAppear { active = true }
            .onChange(of: session.focusedField) { _, _ in active = true }
            .onChange(of: active) { _, focused in
                if focused { reference?.field = session }
                else if reference?.field === session { reference?.field = nil }
            }
            .onDisappear { if reference?.field === session { reference?.field = nil } }
    }
}

private struct ReadingOutline: View {
    @ObservedObject var session: ReadingSession
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("目录").font(.headline)
                Spacer()
                Button("回到开头") { session.go(to: 0) }.foregroundStyle(Ink.accent)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !session.entry.doc.sources.isEmpty {
                        item(session.entry.doc.title, icon: "doc.plaintext", current: session.source == nil) { session.open(nil) }
                        ForEach(session.entry.doc.sources) { source in
                            item(source.name, icon: "paperclip", current: source.id == session.page.sourceID) { session.open(source.id) }
                        }
                        Divider().padding(.vertical, 6)
                    }
                    if session.page.outline.isEmpty {
                        Text("正文没有章节标题").font(.callout).foregroundStyle(Ink.secondary).padding(.vertical, 6)
                    } else {
                        let current = session.page.outline.last { $0.id <= session.offset }?.id
                        ForEach(session.page.outline) { section in
                            item(section.label, icon: nil, current: current == section.id) { session.go(to: section.id) }
                                .padding(.leading, CGFloat(max(0, section.depth - 1)) * 9)
                        }
                    }
                }
            }.frame(maxHeight: 338)
        }.buttonStyle(.plain).padding(16).frame(width: 300)
    }

    private func item(_ name: String, icon: String?, current: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon).frame(width: 16) }
                Text(name).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }.padding(.horizontal, 6).padding(.vertical, 6)
                .foregroundStyle(current ? Ink.accent : Ink.primary)
                .background(current ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }.help(name)
    }
}
