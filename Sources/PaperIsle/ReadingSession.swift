import SwiftUI
import IsleCore

struct ReadingRevision: Hashable {
    let key: EntryKey
    let modified: Date
    let mode: AccessMode
    let libraryRevision: UUID
    init(_ entry: Entry) {
        key = entry.id
        modified = entry.doc.modified
        mode = entry.mode
        libraryRevision = entry.library.revision
    }
}

@MainActor
final class ReadingSession: ObservableObject {
    struct Jump {
        let id = UUID()
        let offset: Int
        var match: NSRange? = nil
    }
    let entry: Entry
    @Published private(set) var pictures = PictureSet.empty {
        didSet { pictureRows = nil }
    }
    let history: ReadingHistory
    @Published private(set) var page: ReadingPage {
        didSet { pictureRows = nil }
    }
    // Scrolling, selections and search publish changes independently. Only
    // replacing the rendered page or its verified thumbnails moves image rows.
    private var pictureRows: [MarkdownPicture]?
    var placedPictures: [MarkdownPicture] {
        if let pictureRows { return pictureRows }
        let rows = MarkdownPicture.reading(page, pictures: pictures)
        pictureRows = rows
        return rows
    }
    @Published private(set) var jump: Jump
    @Published private(set) var matches = ReadingMatches()
    @Published private(set) var selection = 0
    @Published private(set) var progress: Int?
    @Published private(set) var activeSection: Int?
    @Published private(set) var locator: String?
    @Published private(set) var matchedLocation: String?
    @Published var showingOutline = false
    @Published var finding = false
    @Published var findText = ""
    @Published var focusedField = UUID()
    @Published var selectedText: NSRange?
    @Published var writing: WritingTextSelection?
    weak var selectionSource: ReadingText.Coordinator?
    @Published var markedText = [NSRange]()
    @Published var clippingRange: NSRange?
    var visibleTarget: NSRange? { match ?? clippingRange }
    func reveal(_ target: ClippingTarget) {
        guard target.revision == ReadingRevision(entry) else { return }
        dismissFind()
        queryFromList = ""
        open(target.sourceID, at: target.range.location)
        clippingRange = target.range
        jump = Jump(offset: target.range.location, match: target.range)
    }
    private(set) var highlightsID = UUID()
    private(set) var offset: Int
    private var anchors = [UUID?: Int]()
    private(set) var searchTask: Task<Void, Never>?
    private(set) var pictureTask: Task<Void, Never>?
    private var queryFromList: String
    var match: NSRange? { matches.ranges.indices.contains(selection) ? matches.ranges[selection] : nil }
    var source: Source? { entry.doc.sources.first { $0.id == page.sourceID } }

    init(entry: Entry, history: ReadingHistory, query: String = "", target: ReadingSearchTarget? = nil,
         pasted: [NoteImage] = []) {
        self.entry = entry
        self.history = history
        let mark = history.lookup(entry)
        let clean = target?.term ?? ReadingPolicy.query(query)
        queryFromList = clean
        let id = target == nil ? ReadingPage.initialSource(entry, mark: mark, query: clean) : target?.sourceID
        let initial = ReadingPage(entry: entry, sourceID: id)
        let saved = mark?.source == id ? mark?.offset ?? 0 : 0
        page = initial
        offset = saved <= initial.end ? saved : 0
        jump = Jump(offset: offset)
        if let target { locate(target) }
        else if !clean.isEmpty { search(clean, immediate: true) }
        if (!entry.doc.sources.isEmpty || !pasted.isEmpty), entry.doc.body.contains(NoteImage.prefix) {
            let request = PictureRequest(entry.doc, in: entry.library, pasted: pasted)
            if !request.empty {
                pictureTask = Task { [weak self] in
                    guard !Task.isCancelled else { return }
                    let pictures = await PictureSet.load(request, in: entry.library, pasted: pasted)
                    guard !Task.isCancelled else { return }
                    self?.pictures = pictures
                }
            }
        }
    }

    deinit {
        searchTask?.cancel()
        pictureTask?.cancel()
    }

    func scrolled(to value: Int, progress fraction: CGFloat?, visibleMatch: Bool = false, jumpTarget: Int? = nil) {
        guard (0...page.end).contains(value) else { return }
        offset = value
        let atEnd = fraction.map { $0.isFinite && $0 >= PaperReading.bottomFraction } ?? false
        let active = page.sectionID(at: jumpTarget ?? (atEnd ? page.end : value))
        if active != activeSection { activeSection = active }
        history.remember(.init(key: entry.id, modified: entry.doc.modified, source: page.sourceID, offset: value))
        let part = page.location(at: value)
        let matched = visibleMatch ? visibleTarget.flatMap { page.location(at: $0.location) } : nil
        if matched != matchedLocation { matchedLocation = matched }
        let percent = fraction.flatMap { $0.isFinite ? Int((min(1, max(0, $0)) * 100).rounded()) : nil }
        if part != locator { locator = part }
        if progress != percent { progress = percent }
    }

    func open(_ id: UUID?, at location: Int? = nil) {
        showPage(id, at: location, target: nil)
    }

    private func showPage(_ id: UUID?, at location: Int? = nil, target: ReadingSearchTarget?) {
        guard id == nil || entry.doc.sources.contains(where: { $0.id == id }) else { return }
        showingOutline = false
        anchors[page.sourceID] = offset
        if page.sourceID != id {
            clearResults()
            selectedText = nil
            writing = nil
            markedText = []
            page = ReadingPage(entry: entry, sourceID: id)
            locator = nil
            activeSection = nil
            progress = nil
        }
        let anchor = location ?? anchors[id] ?? 0
        go(to: (0...page.end).contains(anchor) ? anchor : 0)
        if let target { locate(target) }
        else { search(finding ? findText : queryFromList, immediate: true) }
    }

    func go(to value: Int) {
        guard (0...page.end).contains(value) else { return }
        clippingRange = nil
        matchedLocation = nil
        showingOutline = false
        jump = Jump(offset: value)
    }

    func fromList(_ target: ReadingSearchTarget?) {
        queryFromList = target?.term ?? ""
        guard !finding else { return }
        if let target {
            showPage(target.sourceID, target: target)
        } else if clippingRange == nil {
            clearResults()
        }
    }

    private func locate(_ target: ReadingSearchTarget) {
        guard let range = page.scope(for: target), range.length > 0 else {
            clearResults()
            ReadingPolicy.log.debug("Search segment has no rendered text")
            return
        }
        // The index may match Markdown syntax removed during rendering. Keep the right
        // segment visible without highlighting a coincidental match in another section.
        go(to: range.location)
        search(target.term, immediate: true, scope: range)
    }

    func perform(_ command: ReadingAction, target: ReadingSearchTarget? = nil) {
        switch command {
        case .searchResult:
            guard let target else { return }
            dismissFind()
            fromList(target)
        case .outline: showingOutline.toggle()
        case .start: go(to: 0)
        case .find:
            if !finding {
                findText = queryFromList
                finding = true
                if !findText.isEmpty { search(findText, immediate: true, preferred: match) }
            }
            focusedField = UUID()
        case .previous, .next:
            guard finding else { perform(.find); return }
            guard !matches.ranges.isEmpty else { return }
            select(matches.next(from: selection, backward: command == .previous))
        }
    }

    func dismissFind() {
        finding = false
        findText = ""
        clearResults()
    }

    func search(_ query: String, immediate: Bool = false, scope: NSRange? = nil, preferred: NSRange? = nil) {
        clearResults()
        let clean = ReadingPolicy.query(query)
        guard !clean.isEmpty else { return }
        let text = page.text
        let span = scope ?? page.searchable
        let target = page.id
        searchTask = Task { [weak self] in
            if !immediate { try? await Task.sleep(for: ReadingPolicy.findDelay) }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) { ReadingMatches.find(clean, in: text, scope: span) }
            let hits = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, let self, self.page.id == target else { return }
            self.highlightsID = UUID()
            self.matches = hits
            if !hits.ranges.isEmpty { self.select(preferred.flatMap { hits.ranges.firstIndex(of: $0) } ?? 0) }
        }
    }

    private func clearResults() {
        searchTask?.cancel()
        searchTask = nil
        clippingRange = nil
        matchedLocation = nil
        highlightsID = UUID()
        matches = ReadingMatches()
        selection = 0
    }

    private func select(_ index: Int) {
        guard matches.ranges.indices.contains(index) else { return }
        selection = index
        let hit = matches.ranges[index]
        jump = Jump(offset: hit.location, match: hit)
    }
}
