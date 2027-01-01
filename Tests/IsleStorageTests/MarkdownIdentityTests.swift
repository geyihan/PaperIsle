import Foundation
import IsleCore
import Testing
@testable import IsleStorage

@Suite("确认 Markdown 身份与快照恢复")
struct MarkdownIdentityTests {
    private enum Fixture {
        static let name = "临时笔记"
        static let title = "文件"
        static let body = "原文"
        static let file = LibraryFormat.wiki + "/文件.md"
        static let pending = "---\r\nid: other-tool\r\n---\r\n新的内容\r\n"
        static let group = "外部目录"
        static let backup = "备份"
        static let restore = "恢复"
        static let shared = "共同资料.txt", sibling = "另一篇", outside = "移出.md"
        static let extra = "# 自定义字段\r\naliases: [旧名]\r\n"
        static let share = "分享"
    }

    private func fixture(_ action: (URL, Library) throws -> Void) throws {
        let fs = FileManager.default
        let work = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: work) }
        let base = try LibraryStore.createMarkdown(at: work.appending(path: Fixture.name), name: Fixture.name)
        try action(work, base)
    }

    @Test("根目录出现不属于纸屿的目录锚点时不接管也不清理")
    func rootAnchor() throws {
        try fixture { _, base in
            let url = base.root.appending(path: LibraryFormat.wiki).appending(path: MarkdownPolicy.anchor)
            let bytes = Data(Fixture.body.utf8)
            try bytes.write(to: url)
            #expect(throws: Problem.self) { try LibraryStore.load(at: base.root) }
            #expect(throws: Problem.self) {
                try LibraryStore.save(Document(title: Fixture.title, body: Fixture.body), in: base)
            }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test("原件缺失时回滚确认，待确认文件字节不变且库仍可重开")
    func failedReconnect() throws {
        try fixture { work, base in
            let source = work.appending(path: Fixture.shared)
            try Data(Fixture.body.utf8).write(to: source)
            let note = Document(title: Fixture.title, body: Fixture.body)
            let saved = try LibraryStore.save(note, in: base, importing: [source])
            let attachment = try #require(saved.documents.first?.sources.first)
            let original = try LibraryStore.sourceURL(attachment, in: saved)
            let file = base.root.appending(path: Fixture.file)
            let external = Data(Fixture.pending.utf8)
            try external.write(to: file, options: .atomic)
            try FileManager.default.removeItem(at: original)
            let staged = try LibraryStore.load(at: base.root)
            let id = try #require(staged.pendingIdentities.keys.first)
            #expect(throws: Problem.self) { try LibraryStore.confirmIdentity(id, in: staged, restoring: note.id) }
            #expect(try Data(contentsOf: file) == external)
            let reopened = try LibraryStore.load(at: base.root)
            #expect(reopened.pendingIdentities == staged.pendingIdentities)
        }
    }

    @Test("临时移出的文档仍引用共用原件，移除另一份引用不能回收它")
    func temporarilyMissing() throws {
        try fixture { work, base in
            let source = work.appending(path: Fixture.shared)
            let bytes = Data(Fixture.body.utf8)
            try bytes.write(to: source)
            let note = Document(title: Fixture.title, body: Fixture.body)
            let saved = try LibraryStore.save(note, in: base, importing: [source])
            let attachment = try #require(saved.documents.first?.sources.first)
            let original = try LibraryStore.sourceURL(attachment, in: saved)
            let sibling = Document(title: Fixture.sibling, body: Fixture.body)
            _ = try LibraryStore.save(sibling, in: saved, importing: [source])
            let file = base.root.appending(path: Fixture.file)
            let outside = work.appending(path: Fixture.outside)
            try FileManager.default.moveItem(at: file, to: outside)
            let current = try LibraryStore.load(at: base.root)
            let other = try #require(current.documents.first)
            let shared = try #require(other.sources.first)
            _ = try LibraryStore.save(other, in: current, removing: [shared.id])
            #expect(try Data(contentsOf: original) == bytes)
            try FileManager.default.moveItem(at: outside, to: file)
            let reopened = try LibraryStore.load(at: base.root)
            #expect(reopened.documents.first { $0.id == note.id }?.sources == [attachment])
        }
    }

    @Test("单篇回收、文件夹回收与整库备份保留外部字段，普通分享不携带", arguments: [false, true])
    func preserveFrontMatter(folder: Bool) throws {
        try fixture { work, base in
            let group = LibraryFolder(name: Fixture.group)
            let tree = try LibraryStore.organize(.create(group), in: base)
            let note = Document(title: Fixture.title, body: Fixture.body, folderID: group.id)
            _ = try LibraryStore.save(note, in: tree)
            let file = base.root.appending(path: LibraryFormat.wiki).appending(path: group.name)
                .appending(path: note.title + MarkdownPolicy.markdown)
            let yaml = "---\r\npaperisle-id: \(note.id.uuidString)\r\n\(Fixture.extra)---\r\n"
            let external = Data((yaml + Fixture.body).utf8)
            try external.write(to: file, options: .atomic)
            let current = try LibraryStore.load(at: base.root)
            let saved = try #require(current.documents.first)
            let trash = work.appending(path: Fixture.outside)
            let removed = try folder
                ? LibraryStore.removeFolder(group.id, from: current, backupAt: trash)
                : LibraryStore.remove(saved, from: current, backupAt: trash)
            let restored = try folder
                ? LibraryStore.restoreFolder(from: trash, in: removed)
                : LibraryStore.restore(from: trash, in: removed)
            #expect(try Data(contentsOf: file) == external)
            let archive = try LibraryBackup.create(restored, at: work.appending(path: Fixture.backup))
            let recovered = try archive.restore(at: work.appending(path: Fixture.restore))
            let relative = String(file.path.dropFirst(base.root.path.count + 1))
            #expect(try Data(contentsOf: recovered.root.appending(path: relative)) == external)
            let copy = try LibraryStore.export(recovered, to: work.appending(path: Fixture.share))
            let shared = try String(contentsOf: copy.root.appending(path: relative), encoding: .utf8)
            #expect(!shared.contains(Fixture.extra))
            #expect(try LibraryStore.load(at: copy.root).documents == recovered.documents)
        }
    }

    @Test("显式确认才为外部文件和目录写入标识，过期确认不会覆盖新内容")
    func confirmation() throws {
        try fixture { _, library in
            let file = library.root.appending(path: Fixture.file)
            let dir = library.root.appending(path: LibraryFormat.wiki).appending(path: Fixture.group)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            try Data(Fixture.body.utf8).write(to: file)
            let first = try LibraryStore.load(at: library.root)
            let stale = try #require(first.documents.first?.id)
            try Data(Fixture.pending.utf8).write(to: file, options: .atomic)
            #expect(throws: Problem.self) { try LibraryStore.confirmIdentity(stale, in: first) }
            #expect(try Data(contentsOf: file) == Data(Fixture.pending.utf8))
            let current = try LibraryStore.load(at: library.root)
            let group = try #require(current.folders.first?.id)
            let adopted = try LibraryStore.confirmIdentity(group, in: current)
            let candidate = try #require(adopted.documents.first?.id)
            #expect(adopted.pendingIdentities.count == 1)
            let saved = try LibraryStore.confirmIdentity(candidate, in: adopted)
            #expect(saved.pendingIdentities.isEmpty)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains("id: other-tool\r\n"))
            #expect(try MarkdownHeader(text).id == saved.documents.first?.id)
            #expect(saved.documents.first?.id != candidate)
            #expect(try LibraryStore.load(at: saved.root).revision == saved.revision)
        }
    }

    @Test("明确恢复原标识可接回丢失的关联，不能抢用仍在生效的标识")
    func reconnectMissing() throws {
        try fixture { _, base in
            let original = Document(title: Fixture.title, body: Fixture.body)
            let first = try LibraryStore.save(original, in: base)
            let link = Document(title: "索引", body: "[[\(Fixture.title)]]", references: [Fixture.title: original.id])
            _ = try LibraryStore.save(link, in: first)
            let file = base.root.appending(path: Fixture.file)
            try Data(Fixture.pending.utf8).write(to: file, options: .atomic)
            let pending = try LibraryStore.load(at: base.root)
            #expect(pending.missingReferences == [original.id])
            let candidate = try #require(pending.pendingIdentities.keys.first)
            #expect(throws: Problem.self) { try LibraryStore.confirmIdentity(candidate, in: pending, restoring: link.id) }
            let restored = try LibraryStore.confirmIdentity(candidate, in: pending, restoring: original.id)
            #expect(restored.missingReferences.isEmpty)
            #expect(restored.documents.contains { $0.id == original.id })
        }
    }

    @Test("打开预检、备份与还原都依据最新正文，备份只含可独立重开的记录")
    func snapshot() throws {
        try fixture { work, base in
            let first = try LibraryStore.save(Document(title: Fixture.title, body: Fixture.body), in: base)
            let opening = try #require(try LibraryOpening.inspect(base.root, download: false))
            let file = base.root.appending(path: Fixture.file)
            let text = try String(contentsOf: file, encoding: .utf8)
            try Data((text + " updated").utf8).write(to: file, options: .atomic)
            #expect(throws: Problem.self) { try opening.confirmed(writable: true) }
            let backup = work.appending(path: Fixture.backup)
            #expect(throws: Problem.self) { try LibraryBackup.create(first, at: backup) }
            let loaded = try LibraryStore.load(at: base.root)
            let result = try LibraryBackup.create(loaded, at: backup)
            let restored = try result.restore(at: work.appending(path: Fixture.restore))
            #expect(restored.id != base.id && restored.documents == loaded.documents)
            #expect(try LibraryStore.load(at: restored.root).documents == loaded.documents)
        }
    }

    @Test("外部新建的双链从正文重建，重名不猜测，代码围栏不生成关联")
    func rebuildExternalLinks() throws {
        try fixture { _, base in
            let target = Document(title: "目标", body: Fixture.body)
            let saved = try LibraryStore.save(target, in: base)
            let first = try LibraryStore.save(Document(title: Fixture.title, body: Fixture.body), in: saved)
            let url = first.root.appending(path: Fixture.file)
            let text = try String(contentsOf: url, encoding: .utf8)
            let body = "[[目标]]\n" + "```\n[[示例]]\n```"
            try text.replacingOccurrences(of: Fixture.body, with: body)
                .write(to: url, atomically: true, encoding: .utf8)
            let current = try LibraryStore.load(at: first.root)
            let note = try #require(current.documents.first { $0.title == Fixture.title })
            #expect(note.references == [target.title: target.id])
            let record = base.root.appending(path: MarkdownPolicy.record(note.id))
            #expect(!FileManager.default.fileExists(atPath: record.path))
            let withSibling = try LibraryStore.save(Document(title: target.title, body: "第二篇"), in: current)
            let ambiguous = try #require(withSibling.documents.first { $0.id == note.id })
            #expect(ambiguous.references.isEmpty)
        }
    }

    @Test("仅改标签不会为与自身同名的外部双链指定另一篇文章")
    func taggingKeepsAmbiguousNativeLinks() throws {
        try fixture { _, base in
            let note = Document(title: Fixture.title, body: Fixture.body)
            let saved = try LibraryStore.save(note, in: base)
            let url = saved.root.appending(path: Fixture.file)
            let second = Document(title: Fixture.title, body: Fixture.sibling)
            let both = try LibraryStore.save(second, in: saved)
            let body = WikiLinks.appending(Fixture.title, to: Fixture.body)
            let text = try String(contentsOf: url, encoding: .utf8)
            try text.replacingOccurrences(of: Fixture.body, with: body).write(to: url, atomically: true, encoding: .utf8)
            let reopened = try LibraryStore.load(at: both.root)
            var edited = try #require(reopened.documents.first { $0.id == note.id })
            try #require(edited.references.isEmpty && edited.body == body)
            edited.tags = [Fixture.group]
            let tagged = try LibraryStore.save(edited, in: reopened)
            let checked = try LibraryStore.load(at: tagged.root)
            let current = try #require(checked.documents.first { $0.id == note.id })
            #expect(current.tags == edited.tags && current.body == body && current.references.isEmpty)
        }
    }

    @Test("在预览与提交之间替换磁盘正文时，拒绝写入且保留外部修改")
    func beforeCommitCheck() throws {
        try fixture { _, base in
            let note = Document(title: Fixture.title, body: Fixture.body)
            let first = try LibraryStore.save(note, in: base)
            let url = base.root.appending(path: Fixture.file)
            let before = try Data(contentsOf: url)
            let replacement = before + Data(Fixture.body.utf8)
            #expect(throws: Problem.self) {
                try LibraryStore.organize(.addTags([note.id], ["示例"]), in: first) { _ in
                    try replacement.write(to: url, options: .atomic)
                }
            }
            #expect(try Data(contentsOf: url) == replacement)
            #expect(try LibraryStore.load(at: base.root).documents.first?.tags.isEmpty == true)
        }
    }
}
