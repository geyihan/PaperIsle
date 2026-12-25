import Darwin
import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("分层 Markdown 磁盘事务")
struct WikiFileTransactionTests {
    private enum Sample {
        static let wiki = LibraryFormat.wiki
        static let folder = wiki + "/课程/第一章"
        static let page = folder + "/随笔.md"
        static let assets = folder + "/随笔.assets"
        static let image = assets + "/原图.png"
        static let old = Data("原文".utf8), new = Data("新文".utf8), other = Data("外部改动".utf8)
        static let digest = LibraryFormat.sha(old)
        static let empty = wiki + "/空文档.md"
        static let privateFile = wiki + "/.private.md"
        static let linked = wiki + "/别名.md"
        static let external = "外部.md"
    }

    private let manager = FileManager.default

    private func temporary(_ body: (URL, Int32) throws -> Void) throws {
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: root.appending(path: Sample.wiki), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try LibraryFiles.inspectRoot(root) { try body(root, $0) }
    }

    private func perform(_ fd: Int32, _ body: (WikiFileTransaction) throws -> Void) throws {
        try body(WikiFileTransaction(rootFD: fd))
    }

    @Test("提交后嵌套文件、空文件和空目录可读，旧图和空父目录按层清理")
    func commit() throws {
        try temporary { root, fd in
            try perform(fd) { tx in
                try tx.write(Sample.old, to: Sample.image)
                try tx.write(Sample.old, to: Sample.empty)
                try tx.verify()
                tx.finish(removing: [:], directories: [])
            }
            let folder = Sample.wiki + "/新目录"
            try perform(fd) { tx in
                try tx.write(Data(), to: Sample.empty, replacing: Sample.digest)
                try tx.ensureDirectory(folder)
                try tx.verify()
                tx.finish(removing: [Sample.image: Sample.digest, Sample.empty: LibraryFormat.sha(Data())],
                          directories: [Sample.assets, Sample.folder, Sample.wiki + "/课程", folder, Sample.wiki])
            }
            #expect(try Data(contentsOf: root.appending(path: Sample.empty)).isEmpty)
            let entries = try manager.contentsOfDirectory(atPath: root.appending(path: Sample.wiki).path)
            #expect(Set(entries) == Set([Sample.empty, folder].map { ($0 as NSString).lastPathComponent }))
        }
    }

    @Test("清单发布前退出还原替换过的原文件、删除新建条目并保留原有目录")
    func rollback() throws {
        try temporary { root, fd in
            let page = root.appending(path: Sample.page)
            try manager.createDirectory(at: page.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Sample.old.write(to: page)
            let original = try #require(try manager.attributesOfItem(atPath: page.path)[.systemFileNumber] as? NSNumber)
            try perform(fd) { tx in
                try tx.write(Sample.new, to: Sample.page, replacing: Sample.digest)
                try tx.write(Sample.new, to: Sample.image)
                try tx.verify()
                #expect(try Data(contentsOf: page) == Sample.new)
            }
            #expect(try Data(contentsOf: page) == Sample.old)
            #expect(try manager.attributesOfItem(atPath: page.path)[.systemFileNumber] as? NSNumber == original)
            #expect(try manager.contentsOfDirectory(atPath: page.deletingLastPathComponent().path) == [page.lastPathComponent])
        }
    }

    @Test("拒绝非法路径、超长组件、超限正文及不匹配的原文摘要")
    func invalidInputs() throws {
        try temporary { root, fd in
            let existing = root.appending(path: Sample.empty)
            try Sample.old.write(to: existing)
            try perform(fd) { tx in
                let paths = ["", Sample.wiki, Sample.privateFile, "/Wiki/a.md", "wiki/a.md", "Wiki/../a.md",
                             "Wiki/./a.md", "Wiki//a.md", "Wiki/.dir/a.md", "Wiki/a.md/", "Wiki/a:b.md",
                             "Wiki/a\\b.md", "Wiki/a\u{0}b.md", "Wiki/ a.md", "Wiki/a.txt",
                             "Wiki/" + String(repeating: "a", count: Int(NAME_MAX)) + ".md"]
                for path in paths { #expect(throws: Problem.self) { try tx.write(Sample.new, to: path) } }
                #expect(throws: Problem.self) { try tx.write(Data(), to: Sample.image) }
                #expect(throws: Problem.self) { try tx.write(Data(count: Policy.maxRecord + 1), to: Sample.page) }
                #expect(throws: Problem.self) { try tx.write(Sample.new, to: Sample.empty) }
                #expect(throws: Problem.self) { try tx.write(Sample.new, to: Sample.empty, replacing: "") }
                #expect(throws: Problem.self) {
                    try tx.write(Sample.new, to: Sample.empty, replacing: LibraryFormat.sha(Sample.other))
                }
                #expect(throws: Problem.self) { try tx.write(Sample.new, to: Sample.page, replacing: Sample.digest) }
            }
            #expect(try Data(contentsOf: existing) == Sample.old)
            #expect(try manager.contentsOfDirectory(atPath: root.appending(path: Sample.wiki).path) == [existing.lastPathComponent])
        }
    }

    @Test("父目录、末端符号链接和硬链接均不能作为写入和清理目标")
    func links() throws {
        try temporary { root, fd in
            let outside = root.appending(path: Sample.external)
            try Sample.old.write(to: outside)
            let alias = Sample.wiki + "/外部"
            try manager.createSymbolicLink(at: root.appending(path: alias), withDestinationURL: root)
            try manager.createSymbolicLink(at: root.appending(path: Sample.linked), withDestinationURL: outside)
            try manager.linkItem(at: outside, to: root.appending(path: Sample.empty))
            let paths = [Sample.linked, Sample.empty, alias + "/" + Sample.external]
            try perform(fd) { tx in
                #expect(throws: Problem.self) { try tx.ensureDirectory(alias + "/子目录") }
                for path in paths {
                    #expect(throws: Problem.self) { try tx.write(Sample.new, to: path, replacing: Sample.digest) }
                }
                try tx.verify()
                tx.finish(removing: Dictionary(uniqueKeysWithValues: paths.map { ($0, Sample.digest) }),
                          directories: [alias])
            }
            for path in paths + [Sample.external] { #expect(try Data(contentsOf: root.appending(path: path)) == Sample.old) }
        }
    }

    @Test("验证时重新核对目录和文件身份，撤销不删除被调换的文件")
    func replaced() throws {
        try temporary { root, fd in
            let folder = root.appending(path: Sample.folder)
            let moved = root.appending(path: Sample.external)
            let page = root.appending(path: Sample.page)
            try perform(fd) { tx in
                try tx.write(Sample.new, to: Sample.page)
                try manager.moveItem(at: folder, to: moved)
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                #expect(throws: Problem.self) { try tx.verify() }
                try manager.removeItem(at: folder)
                try manager.moveItem(at: moved, to: folder)
                try tx.verify()
                try Sample.new.write(to: page, options: .atomic)
                #expect(throws: Problem.self) { try tx.verify() }
            }
            #expect(try Data(contentsOf: page) == Sample.new)
        }
    }

    @Test("清理只移除摘要匹配的旧文件，保留被改写的原图和未登记的同级文档")
    func cleanup() throws {
        try temporary { root, fd in
            try manager.createDirectory(at: root.appending(path: Sample.assets), withIntermediateDirectories: true)
            let image = root.appending(path: Sample.image), page = root.appending(path: Sample.page)
            try Sample.other.write(to: image)
            try Sample.old.write(to: page)
            try perform(fd) { tx in
                try tx.verify()
                tx.finish(removing: [Sample.image: Sample.digest], directories: [Sample.assets, Sample.folder])
            }
            #expect(try Data(contentsOf: image) == Sample.other)
            #expect(try Data(contentsOf: page) == Sample.old)
        }
    }

    @Test("复用原文件时再次检查内容和身份，不允许别名重写或清理误删")
    func preserve() throws {
        try temporary { root, fd in
            let folder = Sample.wiki + "/Notes"
            let path = folder + "/随笔.md"
            let page = root.appending(path: path)
            try manager.createDirectory(at: page.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Sample.old.write(to: page)
            try perform(fd) { tx in
                #expect(throws: Problem.self) { try tx.preserve(path, digest: LibraryFormat.sha(Sample.other)) }
                try tx.preserve(path, digest: Sample.digest)
                #expect(throws: Problem.self) { try tx.ensureDirectory(Sample.wiki + "/notes") }
                #expect(throws: Problem.self) { try tx.write(Sample.new, to: path, replacing: Sample.digest) }
                try tx.verify()
                tx.finish(removing: [path: Sample.digest], directories: [folder])
            }
            #expect(try Data(contentsOf: page) == Sample.old)
            try perform(fd) { tx in
                try tx.preserve(path, digest: Sample.digest)
                try Sample.old.write(to: page, options: .atomic)
                #expect(throws: Problem.self) { try tx.verify() }
            }
            try perform(fd) { tx in
                try tx.preserve(path, digest: Sample.digest)
                try Sample.other.write(to: page)
                #expect(throws: Problem.self) { try tx.verify() }
            }
            #expect(try Data(contentsOf: page) == Sample.other)
        }
    }
}
