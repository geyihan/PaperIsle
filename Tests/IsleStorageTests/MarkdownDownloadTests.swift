import Foundation
import IsleCore
import Testing
@testable import IsleStorage

@Suite("按需下载受管 Markdown 文件")
struct MarkdownDownloadTests {
    private typealias State = MarkdownDownload.Status
    private enum Sample {
        static let library = "测试库", title = "随记", contents = "正文", original = "引用.txt"
        static let article = title + MarkdownPolicy.markdown, other = "外部.md"
        static let legacy = "." + other + MarkdownDisk.Rule.placeholder
        static let unused = "无关.txt"
        static let local = State(cloud: false, conflict: nil, state: nil)
        static let missing = State(cloud: true, conflict: false, state: .notDownloaded)
        static let stale = State(cloud: true, conflict: false, state: .downloaded)
        static let conflict = State(cloud: true, conflict: true, state: .notDownloaded)
        static let unknown = State(cloud: true, conflict: nil, state: .notDownloaded)
    }

    private func fixture(_ run: (Library, URL, URL) throws -> Void) throws {
        let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = work.appending(path: Sample.library, directoryHint: .isDirectory)
        let empty = try LibraryStore.createMarkdown(at: root, name: Sample.library)
        let file = work.appending(path: Sample.original)
        try Data(Sample.contents.utf8).write(to: file)
        let library = try LibraryStore.save(Document(title: Sample.title, body: Sample.contents),
                                            in: empty, importing: [file])
        let source = try #require(library.documents.first?.sources.first)
        try run(library, root.appending(path: LibraryFormat.wiki), try LibraryStore.sourceURL(source, in: library))
    }

    private func request(_ library: Library, states: [String: State],
                         onStart: @escaping (URL) throws -> Void) throws -> Bool {
        let service = MarkdownDownload.Service(inspect: { states[$0.lastPathComponent] ?? Sample.local },
                                               start: onStart)
        return try LibraryFiles.inspectRoot(library.root) { fd in
            try MarkdownDownload(service: service).request(root: library.root, fd: fd, expectedID: library.id)
        }
    }

    @Test("本机可用的目录不申请下载，根身份错误和旧格式拒绝")
    func localAndExpectedID() throws {
        try fixture { library, _, _ in
            #expect(try !LibraryStore.requestMarkdownDownload(at: library.root, expectedID: library.id))
            #expect(throws: Problem.self) {
                try LibraryStore.requestMarkdownDownload(at: library.root, expectedID: UUID())
            }
            let legacy = library.root.deletingLastPathComponent().appending(path: Sample.title)
            _ = try LibraryStore.create(at: legacy, name: Sample.title)
            #expect(throws: Problem.self) { try LibraryStore.requestMarkdownDownload(at: legacy) }
            #expect(try LibraryOpening.inspect(legacy, download: true) != nil)
            #expect(try LibraryOpening.inspect(library.root, download: true)?.library.id == library.id)
        }
    }

    @Test("先下载标志，再下载实际文档，最后核对受引用原件，忽略无关文件")
    func batches() throws {
        try fixture { library, wiki, original in
            for parent in [wiki, original.deletingLastPathComponent()] {
                try Data(Sample.contents.utf8).write(to: parent.appending(path: Sample.unused))
            }
            var states = [Policy.manifest: Sample.missing, Sample.article: Sample.stale,
                          original.lastPathComponent: Sample.missing, Sample.unused: Sample.missing]
            var requests = [String]()
            for expected in [Policy.manifest, Sample.article, original.lastPathComponent] {
                requests.removeAll()
                let pending = try request(library, states: states) { requests.append($0.lastPathComponent) }
                #expect(pending && requests == [expected])
                states[expected] = nil
            }
            #expect(try !request(library, states: states) { _ in Issue.record("不应下载无关文件") })
        }
    }

    @Test("旧式占位先验证归属，未下载文件不作为空正文读取")
    func placeholders() throws {
        try fixture { library, wiki, _ in
            let placeholder = wiki.appending(path: Sample.legacy)
            try Data().write(to: placeholder)
            #expect(throws: Problem.self) { try LibraryStore.load(at: library.root) }
            #expect(throws: Problem.self) { try LibraryOpening.inspect(library.root) }
            #expect(throws: Problem.self) { try LibraryStore.requestMarkdownDownload(at: library.root) }
            var requests = [String]()
            let states = [Sample.legacy: Sample.missing, Sample.article: Sample.stale]
            let waiting = try request(library, states: states) { requests.append($0.lastPathComponent) }
            #expect(waiting && Set(requests) == Set(states.keys))
            try Data(Sample.contents.utf8).write(to: wiki.appending(path: Sample.other))
            #expect(throws: Problem.self) {
                try request(library, states: states) { _ in Issue.record("同名占位冲突") }
            }
        }
    }

    @Test("云状态不明、冲突、目录未就绪时不启动下载，不递归请求整个目录")
    func blocked() throws {
        try fixture { library, _, _ in
            for states in [[Sample.article: Sample.conflict], [Sample.article: Sample.unknown],
                           [LibraryFormat.wiki: Sample.missing]] {
                #expect(throws: Problem.self) {
                    try request(library, states: states) { _ in Issue.record("不应申请下载") }
                }
            }
            #expect(Sample.missing.canDownload(placeholder: false, dataless: false))
            #expect(State(cloud: true, conflict: false, state: nil).canDownload(placeholder: false, dataless: true))
            #expect(!Sample.local.canDownload(placeholder: true, dataless: false))
            #expect(!Sample.conflict.canDownload(placeholder: true, dataless: true))
        }
    }

    @Test("原件的旧式占位可下载，链接和不安全路径不能引发下载")
    func sources() throws {
        try fixture { library, wiki, original in
            let oldName = MarkdownDisk.Rule.dot + original.lastPathComponent + MarkdownDisk.Rule.placeholder
            let placeholder = original.deletingLastPathComponent().appending(path: oldName)
            try FileManager.default.moveItem(at: original, to: placeholder)
            var paths = [String]()
            let pending = try request(library, states: [oldName: Sample.missing]) { paths.append($0.path) }
            #expect(pending && paths == [placeholder.path])
            try FileManager.default.createSymbolicLink(at: original, withDestinationURL: wiki.appending(path: Sample.article))
            #expect(throws: Problem.self) {
                try request(library, states: [oldName: Sample.missing]) { _ in Issue.record("不能下载链接") }
            }
        }
    }

    @Test("下载前再次核对目标，检测原子替换后保留新文件")
    func race() throws {
        try fixture { library, _, _ in
            var calls = 0
            let service = MarkdownDownload.Service(inspect: { url in
                guard url.lastPathComponent == Sample.article else { return Sample.local }
                calls += 1
                if calls == 2 { try Data(Sample.contents.utf8).write(to: url, options: .atomic) }
                return Sample.missing
            }, start: { _ in Issue.record("外部替换后不能申请下载") })
            #expect(throws: Problem.self) {
                try LibraryFiles.inspectRoot(library.root) { fd in
                    try MarkdownDownload(service: service).request(root: library.root, fd: fd)
                }
            }
            #expect(calls == 2)
        }
    }

    @Test("原件与旧式同名占位并存时，加载和申请下载均不能忽略冲突")
    func simultaneousPlaceholder() throws {
        try fixture { library, _, original in
            let placeholder = original.deletingLastPathComponent()
                .appending(path: MarkdownDisk.Rule.dot + original.lastPathComponent + MarkdownDisk.Rule.placeholder)
            let prior = try Data(contentsOf: original)
            try Data().write(to: placeholder)
            #expect(throws: Problem.self) { try LibraryStore.load(at: library.root) }
            #expect(throws: Problem.self) {
                try request(library, states: [placeholder.lastPathComponent: Sample.missing]) { _ in
                    Issue.record("同名占位与原件并存时不得下载")
                }
            }
            #expect(try Data(contentsOf: original) == prior)
            try FileManager.default.removeItem(at: placeholder)
            #expect(try LibraryStore.load(at: library.root).documents == library.documents)
        }
    }

    @Test("占位进入下载队列后真实文件到达，不再向旧名称发出下载请求")
    func arrivedDuringSubmission() throws {
        try fixture { library, wiki, _ in
            let real = wiki.appending(path: Sample.other)
            try Data().write(to: wiki.appending(path: Sample.legacy))
            var seen = false
            let service = MarkdownDownload.Service(inspect: { url in
                guard url.lastPathComponent == Sample.legacy else { return Sample.local }
                if seen { try Data(Sample.contents.utf8).write(to: real) }
                seen = true
                return Sample.missing
            }, start: { _ in Issue.record("不应继续请求已冲突的占位") })
            #expect(throws: Problem.self) {
                try LibraryFiles.inspectRoot(library.root) { fd in
                    try MarkdownDownload(service: service).request(root: library.root, fd: fd, expectedID: library.id)
                }
            }
            #expect(try Data(contentsOf: real) == Data(Sample.contents.utf8))
        }
    }

    @Test("申请首项后库标志被替换，余下请求全部停止")
    func changedLibraryMidBatch() throws {
        try fixture { library, wiki, _ in
            try Data().write(to: wiki.appending(path: Sample.other))
            let marker = library.root.appending(path: Policy.manifest)
            let newMarker = try MarkdownPolicy.encoded(MarkdownPolicy.Marker(id: UUID(), name: Sample.library))
            var requests = [String]()
            #expect(throws: Problem.self) {
                try request(library, states: [Sample.article: Sample.stale, Sample.other: Sample.missing]) {
                    requests.append($0.lastPathComponent)
                    try newMarker.write(to: marker, options: .atomic)
                }
            }
            #expect(requests.count == 1)
            #expect(try Data(contentsOf: marker) == newMarker)
        }
    }

    @Test("下载前替换根目录，即使复制了相同文件也要拒绝")
    func rootReplacement() throws {
        try fixture { library, _, _ in
            let fs = FileManager.default
            var checks = 0
            let service = MarkdownDownload.Service(inspect: { url in
                guard url.lastPathComponent == Sample.article else { return Sample.local }
                checks += 1
                if checks == 2 {
                    let prior = library.root.deletingLastPathComponent().appending(path: Sample.title)
                    try fs.moveItem(at: library.root, to: prior)
                    try fs.copyItem(at: prior, to: library.root)
                }
                return Sample.missing
            }, start: { _ in Issue.record("不可将请求发往替换后的目录") })
            #expect(throws: Problem.self) {
                try LibraryFiles.inspectRoot(library.root) { fd in
                    try MarkdownDownload(service: service).request(root: library.root, fd: fd)
                }
            }
            #expect(checks == 2)
        }
    }

    @Test("每次只请求一批，取消会阻止后续请求")
    func requestLimit() async throws {
        try await Task {
            try fixture { library, wiki, _ in
                var states = [String: State]()
                for index in 0...Policy.maxBatchFiles {
                    let name = String(index) + MarkdownPolicy.markdown
                    try Data().write(to: wiki.appending(path: name))
                    states[name] = Sample.missing
                }
                var paths = Set<String>()
                let waiting = try request(library, states: states) { paths.insert($0.path) }
                #expect(waiting && paths.count == Policy.maxBatchFiles)
                var calls = 0
                #expect(throws: CancellationError.self) {
                    try request(library, states: states) { _ in
                        calls += 1
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
                #expect(calls == 1)
            }
        }.value
    }
}
