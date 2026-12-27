import SwiftUI
import Observation
import IsleCore

enum PDFOriginalUI {
    static let title = "PDF 原页", open = title + "…"
    static let loading = "正在核对原件与选区…"
    static let unavailable = "暂时无法核对原页。请检查知识库和原件，摘录与批注仍保留在本机。"
    static let zoom = "放大原页", fit = "适合窗口", close = "完成", retry = "重新核对"
    static let annotation = "本机批注", quotation = "原文摘录"
    static let add = "添加批注", edit = "编辑批注"
    static let zoomKey: KeyEquivalent = "="
    static let width: CGFloat = 740, height: CGFloat = 630
    static let minimumWidth: CGFloat = 426, minimumHeight: CGFloat = 396
    static let inset: CGFloat = 16, gap: CGFloat = 10, small: CGFloat = 5
    static let textHeight: CGFloat = 124, imageHeight: CGFloat = 128
    static let sourceLines = 2
}

/// The selection remains valid only while the same local clipping and
/// mounted revision are visible. A change to the personal note alone does
/// not change the page, so reading it never requires a second PDF decode.
struct PDFOriginalStamp: Equatable {
    let id: UUID
    let revision: ReadingRevision
    let root: URL
    let source: UUID
    let anchor: PDFTextAnchor
    let quote: Data

    @MainActor static func capture(_ model: Workspace, id: UUID) -> (PDFOriginalStamp, PDFOriginalRequest)? {
        guard case .clippings = model.panel, !model.inProgress, model.clippings.issue == nil,
              let saved = model.clippings.items.first(where: { $0.id == id }) else { return nil }
        let clip = model.clippings.target(saved)
        guard let source = clip.sourceID, let anchor = clip.pdfAnchor,
              model.markdownNotices[clip.key.library] == nil,
              let entry = model.materialEntry(clip.key), CitationDocument(entry: entry).stable,
              entry.doc.sources.contains(where: { $0.id == source && $0.digest == anchor.digest }) else { return nil }
        let stamp = PDFOriginalStamp(id: id, revision: ReadingRevision(entry), root: entry.library.root,
                                     source: source, anchor: anchor, quote: Data(clip.quote.utf8))
        return (stamp, PDFOriginalRequest(entry: entry, item: clip))
    }
}

@MainActor @Observable
final class PDFOriginalSession {
    @ObservationIgnored private var task: Task<Void, Never>?
    private var request: UUID?
    private(set) var stamp: PDFOriginalStamp?
    private(set) var image: CGImage?
    private(set) var failed = false
    var busy: Bool { request != nil }

    deinit { task?.cancel() }

    func clear() {
        request = nil
        task?.cancel()
        task = nil
        stamp = nil
        image = nil
        failed = false
    }

    func invalidateIfNeeded(_ current: PDFOriginalStamp?) {
        guard let stamp, current != stamp else { return }
        clear()
        failed = true
    }

    func start(_ model: Workspace, id: UUID) {
        clear()
        guard let (snapshot, input) = PDFOriginalStamp.capture(model, id: id) else { failed = true; return }
        stamp = snapshot
        let token = UUID()
        request = token
        let worker = Task.detached(priority: .userInitiated) {
            try autoreleasepool { try input.selection().highlightedPage() }
        }
        task = Task { [weak self, weak model] in
            defer {
                if self?.request == token {
                    self?.task = nil
                    self?.request = nil
                }
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                    onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard let self, let model, self.request == token else { return }
                self.invalidateIfNeeded(PDFOriginalStamp.capture(model, id: id)?.0)
                guard self.stamp == snapshot else { return }
                self.image = result
            } catch {
                guard let self, self.request == token else { return }
                self.clear()
                self.failed = true
            }
        }
    }
}

struct PDFOriginalSheet: View {
    private typealias UI = PDFOriginalUI
    @ObservedObject var model: Workspace
    @ObservedObject private var store: ClippingStore
    let id: UUID
    @UIState private var session: PDFOriginalSession
    @UIState private var zoomed = false
    @UIState private var editing: Clipping?
    @Environment(\.dismiss) private var dismiss

    init(model: Workspace, id: UUID, session: PDFOriginalSession? = nil) {
        self.model = model
        store = model.clippings
        self.id = id
        _session = UIState(initialValue: session ?? PDFOriginalSession())
    }

    var body: some View {
        let current = PDFOriginalStamp.capture(model, id: id)?.0
        let clip = store.items.first { $0.id == id }
        let target = clip.map(store.target)
        let image = current == session.stamp ? session.image : nil
        VStack(alignment: .leading, spacing: UI.gap) {
            HStack {
                Text(UI.title).font(.title2.bold())
                if let number = target?.pdfAnchor?.number {
                    Text(PDFPageLabel.format(number)).foregroundStyle(.secondary)
                }
                Spacer()
                if image != nil {
                    Button(zoomed ? UI.fit : UI.zoom) { zoomed.toggle() }.keyboardShortcut(UI.zoomKey)
                }
            }
            if let clip {
                Text(verbatim: target?.attribution ?? clip.attribution).foregroundStyle(.secondary)
                    .lineLimit(UI.sourceLines).help(clip.attribution)
            }
            preview(image).frame(maxWidth: .infinity, minHeight: UI.imageHeight, maxHeight: .infinity)
            Divider()
            if let clip {
                ScrollView {
                    VStack(alignment: .leading, spacing: UI.small) {
                        Text(UI.quotation).font(.headline)
                        Text(verbatim: target?.quote ?? clip.quote)
                        if !clip.note.isEmpty {
                            Text(UI.annotation).font(.headline)
                            Text(verbatim: clip.note)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(maxHeight: UI.textHeight)
            }
            HStack {
                if let clip {
                    Button(clip.note.isEmpty ? UI.add : UI.edit) { editing = clip }
                        .disabled(store.issue != nil || model.writingClipping)
                }
                Spacer()
                Button(UI.close) { session.clear(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(UI.inset)
        .frame(minWidth: UI.minimumWidth, idealWidth: UI.width, minHeight: UI.minimumHeight, idealHeight: UI.height)
        .onAppear { if session.image == nil && !session.busy { session.start(model, id: id) } }
        .onChange(of: current) { _, next in
            zoomed = false
            session.invalidateIfNeeded(next)
        }
        .onDisappear { session.clear() }
        .sheet(item: $editing) { item in
            ClippingEditor(item: item, store: store).environmentObject(model).paperTint()
        }
    }

    @ViewBuilder private func preview(_ value: CGImage?) -> some View {
        if let value {
            if zoomed {
                ScrollView([.horizontal, .vertical]) { Image(decorative: value, scale: 1) }
            } else {
                Image(decorative: value, scale: 1).resizable().scaledToFit()
            }
        } else if session.busy && !session.failed {
            ProgressView(UI.loading)
        } else {
            VStack(spacing: UI.gap) {
                Text(UI.unavailable).foregroundStyle(.secondary)
                Button(UI.retry) { session.start(model, id: id) }
            }
        }
    }
}
