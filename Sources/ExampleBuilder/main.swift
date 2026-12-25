import Foundation
import IsleCore
import IsleStorage

/// Packaging input only. The app opens the exported library read-only.
private struct DemoLibrary: Decodable {
    struct Folder: Decodable {
        let name: String
        let profile: FolderProfile
    }

    struct Example: Decodable {
        let title: String
        let folder: String
        let tags: [String]
        let attributes: [String: String]
        let paragraphs: [String]
        let file: String
        let evidence: [String]

        var body: String { paragraphs.joined(separator: Builder.paragraphBreak) }
        var source: String { evidence.joined(separator: Builder.lineBreak) }
    }

    let name: String
    let folders: [Folder]
    let documents: [Example]

    func validate() throws {
        guard try Organization.folderName(name) == name,
              folders.count == Builder.folderCount,
              documents.count == folders.count * Builder.examplesPerFolder else {
            throw Problem("示例库名称或目录、文档数量不符合要求。")
        }
        var names = Set<String>(), titles = Set<String>(), files = Set<String>()
        for folder in folders {
            guard try Organization.folderName(folder.name) == folder.name,
                  names.insert(Organization.key(folder.name)).inserted,
                  documents.filter({ $0.folder == folder.name }).count == Builder.examplesPerFolder else {
                throw Problem("示例文件夹名称重复或文档归属有误。")
            }
        }
        let targets = Set(documents.map(\.title))
        for item in documents {
            try WikiLinks.validateLabel(item.title)
            try Details.validateAttributes(item.attributes)
            guard titles.insert(Organization.key(item.title)).inserted,
                  !item.tags.isEmpty, try Organization.tags(item.tags) == item.tags,
                  !item.attributes.isEmpty else {
                throw Problem("示例标题重复，或标签、属性缺失或重复。")
            }
            guard try item.file.checked("原件名", limit: Policy.maxFileName) == item.file,
                  !item.file.hasPrefix(Builder.hiddenPrefix),
                  item.file.rangeOfCharacter(from: Builder.separators) == nil,
                  (item.file as NSString).pathExtension == Builder.sourceExtension,
                  files.insert(Organization.key(item.file)).inserted,
                  !item.source.clean.isEmpty, item.source.count <= Policy.maxText else {
                throw Problem("示例原件名无效、重复或内容有误。")
            }
            let labels = try WikiLinks.counts(in: item.body).keys
            guard !labels.isEmpty, !labels.contains(item.title), targets.isSuperset(of: labels) else {
                throw Problem("示例需要有效的同库双链，且不能指向自身。")
            }
        }
    }
}

private enum Builder {
    static let argumentCount = 3, folderCount = 3, examplesPerFolder = 2, sourcesPerDocument = 1
    static let workPrefix = "paperisle-example-", stagedLibrary = "Library"
    static let lineBreak = "\n", paragraphBreak = "\n\n"
    static let sourceExtension = "md", hiddenPrefix = "."
    static let separators = CharacterSet(charactersIn: "/\\:")

    static func build() throws {
        let paths = CommandLine.arguments.dropFirst()
        guard CommandLine.arguments.count == argumentCount,
              let first = paths.first, let last = paths.last, !first.clean.isEmpty, !last.clean.isEmpty else {
            throw Problem("需要样本 JSON 路径和空白输出目录。")
        }
        let input = URL(fileURLWithPath: first)
        let target = URL(fileURLWithPath: last)
        let info = try input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size > .zero, size <= Policy.maxRecord else {
            throw Problem("示例配置须为非空普通文件，且大小不能超过 \(Policy.maxRecord) 字节。")
        }
        let bytes = try Data(contentsOf: input)
        guard bytes.count == size else { throw Problem("示例配置已变化。") }
        let demo = try JSONDecoder().decode(DemoLibrary.self, from: bytes)
        try demo.validate()

        // Build privately so a malformed record cannot leave a partial example in the bundle.
        let work = FileManager.default.temporaryDirectory.appending(path: workPrefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        var library = try LibraryStore.create(at: work.appending(path: stagedLibrary), name: demo.name)
        var folderIDs = [String: UUID]()
        for entry in demo.folders {
            let folder = LibraryFolder(name: entry.name, profile: entry.profile)
            library = try LibraryStore.organize(.create(folder), in: library)
            folderIDs[entry.name] = folder.id
        }
        for item in demo.documents.reversed() {
            guard let parent = folderIDs[item.folder] else { throw Problem("示例文件夹不存在。") }
            let file = work.appending(path: item.file)
            try item.source.write(to: file, atomically: true, encoding: .utf8)
            let document = Document(title: item.title, body: item.body, folderID: parent,
                                    tags: item.tags, attributes: item.attributes)
            library = try LibraryStore.save(document, in: library, importing: [file])
        }
        // Automatic bindings require the target to exist. Resolve forward links
        // only after all titles are present, including links between two guides.
        for document in library.documents where try WikiLinks.counts(in: document.body).count != document.references.count {
            library = try LibraryStore.save(document, in: library)
        }
        let check = try LibraryStore.load(at: library.root)
        guard check.name == demo.name, check.documents.count == demo.documents.count,
              check.folders.count == folderIDs.count, check.folders.allSatisfy({ $0.parentID == nil }) else {
            throw Problem("示例库结构验证失败。")
        }
        for document in check.documents {
            let labels = try WikiLinks.counts(in: document.body).keys
            guard let item = demo.documents.first(where: { $0.title == document.title }),
                  document.folderID == folderIDs[item.folder], document.body == item.body,
                  document.tags == item.tags, document.attributes == item.attributes,
                  document.sources.count == sourcesPerDocument, document.sources.first?.name == item.file,
                  document.references.count == labels.count, labels.allSatisfy({ label in
                      check.documents.contains { $0.title == label && $0.id == document.references[label] }
                  }) else { throw Problem("示例文档、原件或双链验证失败。") }
        }
        _ = try LibraryStore.export(check, to: target)
        print("已验证 \(check.documents.count) 篇示例。")
    }
}

do { try Builder.build() } catch {
    FileHandle.standardError.write(Data((error.localizedDescription + Builder.lineBreak).utf8))
    exit(EXIT_FAILURE)
}
