import SwiftUI
import IsleCore
import IsleStorage
import OSLog

struct LocationRequest: Sendable {
    let original: Clipping
    let prior: ClippingBinding?
    let entry: Entry
    let source: UUID?
    let home: URL
    var target: Clipping { prior?.current.target ?? original }

    func checkDisk() throws {
        try Task.checkCancellation()
        let snapshot = CitationDocument(entry: entry)
        guard original.key.library == entry.id.library, snapshot.stable,
              source == nil || entry.doc.sources.contains(where: { $0.id == source }),
              let disk = try? LibraryStore.loadSelection(at: entry.library.root, ids: [entry.doc.id]),
              disk.id == entry.id.library, let doc = disk.documents.first, disk.documents.count == 1,
              snapshot.matches(Entry(library: disk, mode: entry.mode, doc: doc)) else { throw LocationPolicy.stale }
        try Task.checkCancellation()
    }

    func inspect(search: String) throws -> LocationReview {
        try checkDisk()
        if target.key == entry.id, target.sourceID == source {
            return try LocationReview.inspect(target, entry: entry, location: prior?.current, home: home,
                                              search: search.isEmpty ? nil : search)
        }
        // Only an explicit choice in this sheet can cross document/source IDs.
        let probe = Clipping(id: original.id, key: entry.id, sourceID: source, documentTitle: entry.doc.title,
                             libraryName: entry.libraryName, sourceName: entry.doc.sources.first { $0.id == source }?.name,
                             locator: nil, quote: original.quote, note: "", offset: .zero,
                             created: original.created, modified: entry.doc.modified)
        return try LocationReview.inspect(probe, entry: entry, search: search.isEmpty ? original.quote : search)
    }

    func prepare(_ candidate: LocationReview.Candidate) throws -> ClippingLocation {
        try checkDisk()
        let page = ReadingPage(entry: entry, sourceID: source)
        guard page.sourceID == source else { throw LocationPolicy.invalid }
        let match = try ClippingAnchor.capture(entry: entry, page: page, selection: candidate.range)
        guard match.quote.utf8.elementsEqual(candidate.quote.utf8), match.offset == candidate.range.location,
              match.quote.utf16.count == candidate.range.length else { throw LocationPolicy.invalid }
        let new = Clipping(id: original.id, key: match.key, sourceID: match.sourceID, documentTitle: match.documentTitle,
                           libraryName: match.libraryName, sourceName: match.sourceName, locator: match.locator,
                           quote: match.quote, note: "", offset: match.offset, created: original.created,
                           modified: match.modified, pdfAnchor: match.pdfAnchor)
        return try ClippingLocation(new, in: entry, page: page, method: .confirmed)
    }

    @MainActor func validate(in model: Workspace) throws {
        guard case .clippings = model.panel, model.files.home == home, !model.inProgress,
              !model.writingClipping, model.canSwitchEditor, model.markdownNotices[entry.id.library] == nil,
              model.clippings.items.contains(original), model.clippings.locations.binding(original) == prior,
              let current = model.materialEntry(entry.id), CitationDocument(entry: entry).matches(current) else {
            throw LocationPolicy.stale
        }
        if let tab = model.editor(for: entry.id),
           tab.needsDecision || tab.pendingInput || tab.sourceChanged || tab.closing { throw LocationPolicy.stale }
    }
}

private enum LocationUI {
    static let title = "核对与重新定位"
    static let retry = "定位或原件已变化，无法核对。原始摘录与批注已保留。"
    static let search = "输入原文中的连续文字，或留空查找原句"
    static let hint = "仅更新本机定位。原摘录、批注、笔记和任务均保持原样。"
    static let lines = 3
}

struct LocationSheet: View {
    private typealias UI = PDFOriginalUI
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    let item: Clipping
    @UIState private var document: UUID
    @UIState private var source: UUID?
    @UIState private var query = ""
    @UIState private var report: LocationReview?
    @UIState private var request: LocationRequest?
    @UIState private var choice: LocationReview.Candidate?
    @UIState private var preview: ClippingLocation?
    @UIState private var image: CGImage?
    @UIState private var errorText: String?
    @UIState private var work: Task<Void, Never>?
    @UIState private var token = UUID()

    init(item: Clipping, target: Clipping) {
        self.item = item
        _document = UIState(initialValue: target.key.document)
        _source = UIState(initialValue: target.sourceID)
    }

    private var key: EntryKey { EntryKey(library: item.key.library, document: document) }
    private var entry: Entry? { model.materialEntry(key) }
    private var library: Library? { model.shelves.first { $0.id == key.library }?.library }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            Text(LocationUI.title).font(.title2.bold())
            Text(verbatim: item.quote).lineLimit(LocationUI.lines).textSelection(.enabled)
            if let library {
                HStack {
                    Picker("文档", selection: $document) {
                        if entry == nil { Text("原文档不可用").tag(document) }
                        ForEach(library.documents) { doc in Text(verbatim: doc.title).tag(doc.id) }
                    }.onChange(of: document) { _, _ in source = nil; clear() }
                    Picker("来源", selection: $source) {
                        Text("正文").tag(UUID?.none)
                        if let source, entry?.doc.sources.contains(where: { $0.id == source }) != true {
                            Text("原件不可用").tag(Optional(source))
                        }
                        ForEach(entry?.doc.sources ?? []) { file in Text(verbatim: file.name).tag(Optional(file.id)) }
                    }.onChange(of: source) { _, _ in clear() }
                }
                HStack {
                    TextField(LocationUI.search, text: $query).onSubmit { start() }
                        .onChange(of: query) { _, value in
                            clear()
                            if value.count > ClippingPolicy.maxQuote { query = String(value.prefix(ClippingPolicy.maxQuote)) }
                        }
                    Button("查找位置") { start() }.disabled(work != nil || entry == nil)
                }
            } else { Text(LocationReview.State.unavailable.rawValue) }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: UI.gap) {
                    if let preview {
                        Text(verbatim: preview.target.attribution).font(.headline)
                        Text(verbatim: preview.target.quote).textSelection(.enabled)
                        if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
                    } else if let report {
                        Text(report.state.rawValue).font(.headline)
                        if let prior = report.history { Text("历史上下文").font(.caption); Text(verbatim: prior) }
                        ForEach(report.candidates) { hit in
                            Button { start(hit) } label: {
                                VStack(alignment: .leading) {
                                    Text(hit.locator ?? "正文").foregroundStyle(.secondary)
                                    Text(verbatim: hit.context).multilineTextAlignment(.leading)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.disabled(work != nil)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if work != nil { ProgressView(UI.loading) }
            if let errorText { Text(errorText).foregroundStyle(.red) }
            Text(LocationUI.hint).font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("取消") { clear(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if preview != nil {
                    Button("返回") { preview = nil; image = nil; choice = nil }.disabled(work != nil)
                    Button("确认重新定位") { start(choice, confirm: true) }.disabled(work != nil)
                }
            }
        }.padding(UI.inset).frame(width: UI.width, height: UI.height)
            .onAppear { if entry != nil { start() } }
            .onDisappear { clear() }
            .onChange(of: entry.map(ReadingRevision.init)) { _, _ in clear() }
            .onChange(of: library?.root) { _, _ in clear() }
            .onChange(of: model.markdownNotices[item.key.library]) { _, _ in clear() }
    }

    private func clear() {
        token = UUID()
        work?.cancel()
        work = nil
        report = nil
        request = nil
        preview = nil
        image = nil
        choice = nil
        errorText = nil
    }

    private func start(_ hit: LocationReview.Candidate? = nil, confirm: Bool = false) {
        guard work == nil, let entry else { return }
        if hit == nil { clear() }
        let snapshot = request ?? LocationRequest(original: item, prior: model.clippings.locations.binding(item),
                                                  entry: entry, source: source, home: model.files.home)
        let id = token
        let search = query.clean
        errorText = nil
        work = Task {
            defer { if token == id { work = nil } }
            do {
                try snapshot.validate(in: model)
                if let hit {
                    let worker = Task.detached(priority: .userInitiated) { () throws -> (ClippingLocation, CGImage?) in
                        let next = try snapshot.prepare(hit)
                        let pdf = next.target.pdfAnchor != nil
                            ? try PDFOriginalRequest(entry: entry, item: next.target).selection().highlightedPage() : nil
                        return (next, pdf)
                    }
                    let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                      onCancel: { worker.cancel() })
                    guard token == id, !Task.isCancelled else { return }
                    try snapshot.validate(in: model)
                    if confirm {
                        guard result.0 == preview else { throw LocationPolicy.stale }
                        try model.clippings.relocate(item, to: result.0, expected: snapshot.prior)
                        dismiss()
                    } else {
                        choice = hit
                        preview = result.0
                        image = result.1
                    }
                } else {
                    let worker = Task.detached(priority: .userInitiated) { try snapshot.inspect(search: search) }
                    let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                      onCancel: { worker.cancel() })
                    guard token == id, !Task.isCancelled else { return }
                    try snapshot.validate(in: model)
                    request = snapshot
                    report = result
                }
            } catch {
                guard token == id, !Task.isCancelled else { return }
                errorText = LocationUI.retry
                LocationPolicy.log.warning("Location check stopped, no changes applied")
            }
        }
    }
}
