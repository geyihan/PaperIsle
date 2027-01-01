import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct TaskTransferTests {
    private actor Destination: TaskDestination {
        enum Mode { case success, denied, interrupted, malformed }
        private(set) var requests = [TaskSubmission]()
        private(set) var queries = [[String]]()
        let mode: Mode
        init(_ mode: Mode = .success) { self.mode = mode }
        func create(_ request: TaskSubmission) async throws -> TaskReceipt {
            requests.append(request)
            switch mode {
            case .success: return TaskReceipt(id: "id-123")
            case .denied: throw TaskNotCreated("无权限")
            case .interrupted: throw CancellationError()
            case .malformed: return TaskReceipt(id: "/add?invalid")
            }
        }
        func statuses(_ ids: [String]) async throws -> [String: TaskLinkStatus] {
            queries.append(ids)
            if ids.contains("partial") { return [:] }
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, $0 == "deleted" ? .missing : .completed) })
        }
    }

    private let selected = "核验本次发布的时间"
    private func draft() throws -> TaskDraft {
        let doc = Document(title: "回顾", body: "## 双向链接\n\n\(selected)\n第二行文本。\n\n未发送的其他内容")
        let library = Library(id: UUID(), name: "原始库名", revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: "隔离"), documents: [doc])
        let entry = Entry(library: library, mode: .readOnly, doc: doc)
        let page = ReadingPage(entry: entry, sourceID: nil)
        let range = (page.text as NSString).range(of: selected)
        let anchor = try ClippingAnchor.capture(entry: entry, page: page, selection: range)
        return TaskDraft(entry: entry, anchor: anchor)
    }

    private func isolated(_ run: (TaskLinkStore, URL) async throws -> Void) async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try await run(TaskLinkStore(home: home), home)
    }

    @Test func requestMinimizesSourceAndProtectsEditedTitle() throws {
        var form = try draft()
        let due = Date(timeIntervalSince1970: 1_900_000_000)
        form.due = due
        form.project = "  实施阶段  "
        form.tagText = "负责人，核对, 先做"
        let request = try form.submission()
        #expect(request.title == selected)
        #expect(request.project == "实施阶段" && request.tags == ["负责人", "核对", "先做"])
        #expect(request.due == due && request.note.hasSuffix(form.route.address))
        #expect(request.note.contains(selected) && request.note.contains("隔离 · 回顾 · 双向链接"))
        #expect(!request.note.contains("未发送") && !request.note.contains("第二行文本"))
        form.includeQuote = false
        let hidden = try form.submission()
        #expect(hidden.title == "回顾")
        #expect(!hidden.note.contains(selected) && !hidden.note.contains("双向链接"))
        #expect(hidden.note.contains("隔离 · 回顾") && hidden.note.hasSuffix(form.route.address))
        form.includeQuote = true
        #expect(form.title == selected)
        form.title = "新标题"
        form.includeQuote = false
        #expect(form.title == "新标题")
    }

    @Test func routeRequiresCanonicalPathAndDoesNotAcceptOtherActions() throws {
        let link = try draft().route
        let url = try #require(URL(string: link.address))
        #expect(ReadingDestination(url) == .task(link))
        #expect(Desktop.destination(url) == nil)
        let oldURL = try #require(URL(string: link.key.link))
        #expect(ReadingDestination(oldURL) == .document(link.key))
        for value in [link.address + "/", link.address + "?x", link.address + "#", link.address + "/x",
                      link.address.replacingOccurrences(of: "://", with: "://x@"),
                      link.address.replacingOccurrences(of: "task/", with: "task:88/"),
                      link.address.replacingOccurrences(of: link.id.uuidString, with: "bad")] {
            let test = try #require(URL(string: value))
            #expect(ReadingDestination(test) == nil)
        }
        for value in ["", "omnifocus:///add?name=x", "omnifocus:///task/%2F", "omnifocus:///task/a?",
                      "omnifocus:///task/foo#frag", "omnifocus:///task/foo/bar", "omnifocus:///task/"] {
            #expect(throws: Problem.self) { try TaskLinkPolicy.taskID(value) }
        }
        #expect(try TaskLinkPolicy.taskID(TaskLinkPolicy.remoteURL("A_a-9").absoluteString) == "A_a-9")
    }

    @Test func disabledExtensionBlocksCreationRefreshAndRecoveryBeforeTransport() async throws {
        try await isolated { store, _ in
            let target = Destination()
            let transfer = TaskTransfer(store: store, destination: target) { false }
            let form = try draft()
            await #expect(throws: Problem.self) { try await transfer.submit(form) }
            #expect(store.items.isEmpty)
            let route = form.route
            try store.reserve(id: route.id, key: route.key, anchor: form.anchor, title: selected)
            let item = try #require(store.items.first)
            let remote = "task_1"
            let url = try TaskLinkPolicy.remoteURL(remote)
            await #expect(throws: Problem.self) { try await transfer.recover(item, pasted: url.absoluteString) }
            try store.bind(id: item.id, remoteID: remote)
            await #expect(throws: Problem.self) { try await transfer.refresh(route.key) }
            #expect(await target.requests.isEmpty)
            #expect(await target.queries.isEmpty)
            #expect(!transfer.busy)
        }
    }

    @Test func invalidValuesNeverReachDestination() async throws {
        try await isolated { store, _ in
            let target = Destination()
            let transfer = TaskTransfer(store: store, destination: target) { true }
            var form = try draft()
            for invalid in ["", " ", "\n记录", "a\u{0}b", String(repeating: "x", count: TaskLinkPolicy.maxTitle + 1)] {
                form.title = invalid
                await #expect(throws: Problem.self) { try await transfer.submit(form) }
            }
            form.title = selected
            for invalid in ["x,,y", "a，", "x,x", "a\nb", String(repeating: "x", count: TaskLinkPolicy.maxName + 1)] {
                form.tagText = invalid
                await #expect(throws: Problem.self) { try await transfer.submit(form) }
            }
            form.tagText = ""
            for invalid in [TimeInterval.nan, .infinity, -.infinity] {
                form.due = Date(timeIntervalSince1970: invalid)
                await #expect(throws: Problem.self) { try await transfer.submit(form) }
            }
            #expect(await target.requests.isEmpty)
            #expect(store.items.isEmpty && !transfer.busy)
        }
    }

    @Test func legacyDueRangeKeepsInclusiveBoundaries() throws {
        var form = try draft()
        for boundary in [TaskLinkPolicy.firstDue, TaskLinkPolicy.lastDue] {
            form.due = boundary
            #expect(try form.submission().due == boundary)
        }
    }

    @Test func durableReceiptAndDocumentScopedRefresh() async throws {
        try await isolated { store, home in
            let target = Destination()
            let transfer = TaskTransfer(store: store, destination: target) { true }
            let form = try draft()
            let key = form.route.key
            try await transfer.submit(form)
            let fresh = TaskLinkStore(home: home)
            let link = try #require(fresh.items.first)
            #expect(link.id == form.route.id && link.remoteID == "id-123" && link.anchor == form.anchor)
            await #expect(throws: Problem.self) { try await transfer.submit(form) }
            let outside = EntryKey(library: UUID(), document: key.document)
            let id = UUID()
            try store.reserve(id: id, key: outside, anchor: nil, title: "其他库")
            try store.bind(id: id, remoteID: "outside")
            try await transfer.refresh(key)
            #expect(await target.queries == [["id-123"]])
            #expect(await target.requests.count == 1)
            #expect(store.items.first(where: { $0.key == key })?.status == .completed)
            #expect(store.items.first(where: { $0.key == outside })?.status == .open)
            try store.remove(id: link.id)
            #expect(store.items.count == 1)
        }
    }

    @Test func denialReleasesReservationButAmbiguousRepliesRemainRecoverable() async throws {
        try await isolated { store, home in
            let form = try draft()
            let denied = TaskTransfer(store: store, destination: Destination(.denied)) { true }
            await #expect(throws: TaskNotCreated.self) { try await denied.submit(form) }
            #expect(TaskLinkStore(home: home).items.isEmpty)
            let target = Destination(.interrupted)
            let transfer = TaskTransfer(store: store, destination: target) { true }
            await #expect(throws: Problem.self) { try await transfer.submit(form) }
            let pending = try #require(TaskLinkStore(home: home).items.first)
            #expect(pending.remoteID == nil && pending.anchor == form.anchor)
            await #expect(throws: Problem.self) { try await transfer.submit(form) }
            #expect(await target.requests.count == 1)
            await #expect(throws: Problem.self) { try await transfer.recover(pending, pasted: "omnifocus:///add") }
            #expect(await target.queries.isEmpty)
            await #expect(throws: Problem.self) { try await transfer.recover(pending, pasted: "omnifocus:///task/deleted") }
            do {
                let active = try OmniWriteCheckpoint(home: home).acquire()
                defer { withExtendedLifetime(active) {} }
                let queries = await target.queries
                await #expect(throws: Problem.self) {
                    try await transfer.recover(pending, pasted: "omnifocus:///task/verified")
                }
                #expect(await target.queries == queries)
                #expect(store.items == [pending])
            }
            try await transfer.recover(pending, pasted: "omnifocus:///task/verified")
            #expect(store.items.first?.status == .completed && store.items.first?.remoteID == "verified")
            #expect(store.items.first?.id == form.route.id)
        }
    }

    @Test func pendingReceiptCannotBeBoundToHistoricalOccurrence() async throws {
        try await isolated { store, _ in
            let form = try draft()
            let target = Destination(.interrupted)
            let transfer = TaskTransfer(store: store, destination: target) { true }
            await #expect(throws: Problem.self) { try await transfer.submit(form) }
            let pending = try #require(store.items.first)
            let historical = TaskLinkPolicy.remotePrefix + "cycle.1"
            await #expect(throws: Problem.self) { try await transfer.recover(pending, pasted: historical) }
            #expect(await target.queries.isEmpty)
            #expect(store.items == [pending] && !transfer.busy)
        }
    }

    @Test func invalidReceiptAndIncompleteRefreshNeverOverwriteSnapshot() async throws {
        try await isolated { store, _ in
            let form = try draft()
            let transfer = TaskTransfer(store: store, destination: Destination(.malformed)) { true }
            await #expect(throws: Problem.self) { try await transfer.submit(form) }
            let pending = try #require(store.items.first)
            #expect(pending.remoteID == nil)
            try store.bind(id: pending.id, remoteID: "partial")
            let before = store.items
            await #expect(throws: Problem.self) { try await transfer.refresh(form.route.key) }
            #expect(store.items == before)
        }
    }
}
