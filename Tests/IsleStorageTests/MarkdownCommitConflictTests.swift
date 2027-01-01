import Darwin
import Foundation
import IsleCore
@testable import IsleStorage
import Testing

@Suite("原生 Markdown 云盘提交与竞态")
struct MarkdownCommitConflictTests {
    private enum Sample {
        static let name = "读书摘记", title = "溪流", tag = "新标签"
        static let prior = "溪流经过村庄", addition = "本机草稿补记", remote = "外部更新"
        static let incoming = "路标" + MarkdownPolicy.markdown
        static let placeholder = MarkdownDisk.Rule.dot + incoming + MarkdownDisk.Rule.placeholder
        static let related = "旁记", reference = "补录.txt", unused = "未引用.txt"
        static let original = Data("本机".utf8), changed = Data("外部".utf8)
        static let pending = Policy.originals + MarkdownPolicy.separator +
            LibraryFormat.sha(original) + MarkdownDisk.Rule.dot + (reference as NSString).pathExtension
    }

    @Test("未提交原件仅清理本事务字节，同一文件等长原位改写后必须保留", arguments: [true, false])
    func pendingOriginal(edited: Bool) throws {
        try fixture { library, _ in
            let file = library.root.appending(path: Sample.pending)
            func abort() throws {
                let folder = try LibraryFiles(library.root, writing: true)
                try withExtendedLifetime(folder) {
                    try folder.addBlob(Sample.original, to: Sample.pending)
                    try #require(Data(contentsOf: file) == Sample.original)
                    if edited {
                        let writer = try FileHandle(forWritingTo: file)
                        defer { try? writer.close() }
                        let initial = try LibraryFiles.Identity.file(writer.fileDescriptor)
                        try writer.write(contentsOf: Sample.changed)
                        try writer.synchronize()
                        try #require(initial.matches(AT_FDCWD, name: file.path))
                    }
                }
            }
            try abort()
            if edited {
                #expect(try Data(contentsOf: file) == Sample.changed)
            } else {
                #expect(!FileManager.default.fileExists(atPath: file.path))
            }
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
        }
    }

    private func fixture(_ body: (Library, URL) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: root) }
        let empty = try LibraryStore.createMarkdown(at: root, name: Sample.name)
        let article = Document(title: Sample.title, body: Sample.prior)
        let library = try LibraryStore.save(article, in: empty)
        let wiki = root.appending(path: LibraryFormat.wiki, directoryHint: .isDirectory)
        try body(library, wiki.appending(path: Sample.title + MarkdownPolicy.markdown))
    }

    // Same descriptor lock, projection and transaction as LibraryFiles.publish.
    // Inject external changes deterministically while the old bytes can still be restored.
    private func publish(_ library: Library, service: MarkdownDownload.Service = .system,
                         beforeStaging: () throws -> Void = {},
                         beforeCommit: () throws -> Void = {}) throws {
        try LibraryFiles.inspectRoot(library.root) { fd in
            try #require(flock(fd, LOCK_EX | LOCK_NB) == .zero)
            defer { _ = flock(fd, LOCK_UN) }
            var disk = MarkdownDisk(root: library.root, fd: fd, service: service)
            disk.captureForWriting = true
            let volume = try MarkdownVolume(disk: disk, marker: .init(id: library.id, name: library.name))
            var next = volume.manifest
            for page in next.documents {
                for source in page.sources { _ = try volume.readResource(source.path, limit: Policy.maxBytes) }
            }
            let index = try #require(next.documents.indices.first)
            next.documents[index].tags = [Sample.tag]
            try beforeStaging()
            try volume.publish(next, rootFD: fd, verifyRoot: beforeCommit)
        }
    }

    @Test("同一原件被多篇文章引用，只复核一次，忽略未引用原件；重连冲突或换件时保护原文",
          arguments: [true, false])
    func sharedOriginal(cloud: Bool) throws {
        try fixture { library, article in
            let local = library.root.appending(path: Sample.reference)
            let prior = Data(Sample.prior.utf8)
            try prior.write(to: local)
            let first = try #require(library.documents.first)
            let attached = try LibraryStore.save(first, in: library, importing: [local])
            let second = Document(title: Sample.related, body: Sample.prior)
            let both = try LibraryStore.save(second, in: attached, importing: [local])
            let original = try #require(both.documents.first?.sources.first)
            let target = try LibraryStore.sourceURL(original, in: both)
            let unrelated = target.deletingLastPathComponent().appending(path: Sample.unused)
            try prior.write(to: unrelated)
            let text = try Data(contentsOf: article)
            let remote = Data(Sample.remote.utf8)
            var submitted = false, inspections = 0
            let service = MarkdownDownload.Service(inspect: { url in
                if url.lastPathComponent == Sample.unused { Issue.record("不能检查未引用原件") }
                if cloud, url.lastPathComponent == target.lastPathComponent {
                    if submitted { inspections += 1 }
                    return .init(cloud: true, conflict: submitted, state: .current)
                }
                return .init(cloud: false, conflict: nil, state: nil)
            }, start: { _ in Issue.record("提交不能下载原件") })
            #expect(throws: Problem.self) {
                try publish(both, service: service, beforeCommit: {
                    submitted = true
                    if !cloud { try remote.write(to: target, options: .atomic) }
                })
            }
            #expect(submitted)
            #expect(inspections == (cloud ? 1 : 0))
            #expect(try Data(contentsOf: target) == (cloud ? prior : remote))
            #expect(try Data(contentsOf: article) == text)
            #expect(try Data(contentsOf: unrelated) == prior)
            if !cloud { try prior.write(to: target, options: .atomic) }
            #expect(try LibraryStore.load(at: library.root).documents == both.documents)
            submitted = false
            inspections = 0
            let ready = MarkdownDownload.Service(inspect: { url in
                if submitted, url.lastPathComponent == target.lastPathComponent { inspections += 1 }
                return .init(cloud: true, conflict: false, state: .current)
            }, start: { _ in Issue.record("原件已在本机") })
            try publish(both, service: ready, beforeCommit: { submitted = true })
            #expect(inspections == 1)
        }
    }

    @Test("提交时才出现未解决冲突或旧云端版本，不下载、不丢失原文，可在同步完成后重试",
          arguments: [true, false])
    func lateCloudStatus(conflict: Bool) throws {
        try fixture { library, article in
            let prior = try Data(contentsOf: article)
            var reconnected = false, detected = false
            let service = MarkdownDownload.Service(inspect: { url in
                if reconnected, url.lastPathComponent == article.lastPathComponent {
                    detected = true
                    return .init(cloud: true, conflict: conflict, state: conflict ? .current : .downloaded)
                }
                return .init(cloud: true, conflict: false, state: .current)
            }, start: { _ in Issue.record("保存不能隐式触发下载") })
            #expect(throws: Problem.self) {
                try publish(library, service: service, beforeCommit: { reconnected = true })
            }
            #expect(detected)
            #expect(try Data(contentsOf: article) == prior)
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
            reconnected = false
            try publish(library, service: service)
            #expect(try LibraryStore.load(at: library.root).documents.first?.tags == [Sample.tag])
        }
    }

    @Test("重连时新增文档或未下载占位，回滚本机改动，外部文件保留，可再保存",
          arguments: [Sample.incoming, Sample.placeholder])
    func reconnect(entry: String) throws {
        try fixture { library, article in
            let prior = try Data(contentsOf: article)
            let incoming = article.deletingLastPathComponent().appending(path: entry)
            let external = Data(Sample.remote.utf8)
            var draft = try #require(library.documents.first)
            draft.body += Sample.addition
            #expect(throws: Problem.self) {
                try publish(library, beforeCommit: {
                    try #require(Data(contentsOf: article) != prior)
                    try external.write(to: incoming)
                })
            }
            #expect(try Data(contentsOf: incoming) == external)
            #expect(try Data(contentsOf: article) == prior)
            #expect(throws: Problem.self) { try LibraryStore.save(draft, in: library) }
            try FileManager.default.removeItem(at: incoming)
            let reloaded = try LibraryStore.load(at: library.root)
            #expect(reloaded.revision == library.revision)
            let saved = try LibraryStore.save(draft, in: reloaded)
            #expect(saved.documents.first?.body == Sample.prior + Sample.addition)
            #expect(saved.documents.first?.tags.isEmpty == true)
        }
    }

    @Test("投影后原子换件，即使字节一致也不向新文件写入旧编辑")
    func replacedBeforeStaging() throws {
        try fixture { library, article in
            let prior = try Data(contentsOf: article)
            #expect(throws: Problem.self) {
                try publish(library, beforeStaging: { try prior.write(to: article, options: .atomic) })
            }
            #expect(try Data(contentsOf: article) == prior)
        }
    }

    @Test("提交前外部编辑器原子更新同一文件，拒绝本次提交且不回滚外部字节")
    func replacedAfterStaging() throws {
        try fixture { library, article in
            let current = try String(contentsOf: article, encoding: .utf8)
            let external = Data(current.replacingOccurrences(of: Sample.prior, with: Sample.remote).utf8)
            #expect(throws: Problem.self) {
                try publish(library, beforeCommit: { try external.write(to: article, options: .atomic) })
            }
            #expect(try Data(contentsOf: article) == external)
        }
    }

    @Test("外部编辑器仍持有原文件，交换或撤下后继续写入，回滚原文件并保留新字节",
          arguments: [true, false])
    func openDescriptor(withdraw: Bool) throws {
        try fixture { library, article in
            let prior = try Data(contentsOf: article)
            let addition = Data(Sample.remote.utf8)
            let path = LibraryFormat.wiki + MarkdownPolicy.separator + article.lastPathComponent
            let handle = try FileHandle(forWritingTo: article)
            defer { try? handle.close() }
            let identity = try LibraryFiles.Identity.file(handle.fileDescriptor)
            try LibraryFiles.inspectRoot(library.root) { fd in
                try #require(flock(fd, LOCK_EX | LOCK_NB) == .zero)
                defer { _ = flock(fd, LOCK_UN) }
                let transaction = try WikiFileTransaction(rootFD: fd, native: true)
                if withdraw {
                    try transaction.withdraw(path, digest: LibraryFormat.sha(prior))
                } else {
                    try transaction.write(Data(Sample.addition.utf8), to: path, replacing: LibraryFormat.sha(prior))
                }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: addition)
                try handle.synchronize()
                #expect(throws: Problem.self) { try transaction.verify() }
            }
            #expect(identity.matches(AT_FDCWD, name: article.path))
            #expect(try Data(contentsOf: article) == prior + addition)
            #expect(try LibraryStore.load(at: library.root).documents.first?.body.hasSuffix(Sample.remote) == true)
        }
    }
}
