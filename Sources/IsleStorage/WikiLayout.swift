import Darwin
import Foundation
import IsleCore

package struct ImageMovePreview: Equatable, Sendable {
    package let original: String
    package let destination: String
}

/// Persist only exceptions to the default name. A retained path consists of
/// independently checked components below Wiki, never a URL or a raw file path.
struct WikiSlot: Codable, Equatable, Sendable {
    var ordinal: Int
    var retained: [String]?

    func validate() throws {
        guard WikiLayout.ordinals.contains(ordinal) else { throw LibraryFormat.invalid }
        if let retained {
            guard retained.last?.hasSuffix(WikiLayout.assets) == true else { throw LibraryFormat.invalid }
            _ = try WikiLayout.directory(retained)
        }
    }
}

struct WikiLayout {
    static let assets = ".assets"
    static let maximumFolders = Policy.maxManifest / UUID().uuidString.utf8.count
    static let ordinals = 1...(Policy.maxTopics + maximumFolders)
    static let maxFiles = Policy.maxTopics * (Policy.maxFiles + 1)
    static let maxBytes = Policy.maxLibrary
    static let tooLarge = Problem("按目录保存的正文和配图合计超过 \(maxBytes / Policy.mebibyte) MiB，未提交本次更改。")
    private static let separator = "/", dot = ".", substitute = "_"
    private static let markdown = dot + LibraryFormat.markdownExtension
    private static let extensions = [".markdown", markdown]
    private static let allowed = LibraryFormat.safeTitle.union(.init(charactersIn: "."))
    private static let maxStem = Policy.maxFolderName - assets.count
    private static let invalidPath = Problem("目录路径过长、以点开头或包含非法字符，请缩短或修改名称后再整理。")
    private static let caseOnly = Problem("仅修改名称的大小写可能指向同一文件。请先改为其他名称，再改为目标名称。")
    private static let collision = Problem("目录与保留的图片位置重名。请修改文件夹名称后重试。")
    private static let parent = ".."
    private static let recordSuffix = ".record"
    static let imagePrefix = "image-"
    static let digestCharacters = 20
    private static let urlCharacters = CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))

    struct Entry {
        let folder: [String]
        let stem: String
        let slot: WikiSlot
        func imageLink(_ item: LibraryFormat.Original) throws -> String {
            let common = zip(folder, location).prefix { $0 == $1 }.count
            let relative = Array(repeating: parent, count: folder.count - common) + location.dropFirst(common)
            let escaped = try relative.map { part in
                guard let value = part.addingPercentEncoding(withAllowedCharacters: urlCharacters) else { throw invalidPath }
                return value
            }.joined(separator: separator)
            return escaped + separator + imageName(item)
        }

        func imageName(_ item: LibraryFormat.Original) -> String {
            imagePrefix + item.digest.prefix(digestCharacters) + dot + item.ext
        }

        var home: [String] { folder + [stem + assets] }
        var location: [String] { slot.retained ?? home }
        var images: String { path(location) }
        var markdownPath: String { path(folder + [stem + markdown]) }

        /// Leave the original bytes and editor offsets independent of disk depth.
        /// Only managed, full-line images outside fenced code have a destination.
        func render(_ page: LibraryFormat.Page, bytes: Data, original: (String) throws -> Data) throws -> Rendered {
            let body = try page.body(in: bytes)
            if body.isEmpty {
                // Older imports often consist of a single original and an empty
                // editor body. Keep the complete Markdown, including line endings.
                if page.sources.count == 1, let item = page.sources.first, extensions.contains(dot + item.ext) {
                    let source = try original(item.path)
                    guard source.count <= Policy.maxRecord, LibraryFormat.sha(source) == item.digest else {
                        throw LibraryFormat.changed
                    }
                    return Rendered(markdown: source, pictures: [:])
                }
                guard var article = String(data: bytes, encoding: .utf8) else { throw LibraryFormat.invalid }
                let prefix = String(repeating: parent + separator, count: folder.count)
                for item in page.sources {
                    let link = "](\(parent)/\(item.path))"
                    article = article.replacingOccurrences(of: link, with: "](\(prefix)\(parent)/\(item.path))")
                }
                return Rendered(markdown: Data(article.utf8), pictures: [:])
            }
            let owned = Dictionary(uniqueKeysWithValues: page.sources.compactMap {
                NoteImage.isImage($0.name) ? (parent + separator + $0.path, $0) : nil
            })
            var pictures = [String: LibraryFormat.Original]()
            let output = try NoteImage.rewriting(body) { target in
                guard let item = owned[target] else { throw NoteImage.missing }
                let name = imageName(item)
                let target = images + separator + name
                guard target.utf8.count < Int(PATH_MAX),
                      pictures[target].map({ $0.digest == item.digest }) ?? true else { throw invalidPath }
                pictures[target] = item
                return try imageLink(item)
            }
            if let raw = page.recoveryHeader {
                let text = try MarkdownHeader(raw).render(id: page.id, tags: page.tags ?? [], body: output)
                return Rendered(markdown: Data(text.utf8), pictures: pictures)
            }
            guard output.utf8.count <= Policy.maxRecord else { throw invalidPath }
            return Rendered(markdown: Data(output.utf8), pictures: pictures)
        }
    }

    struct Rendered {
        let markdown: Data
        let pictures: [String: LibraryFormat.Original]
    }

    private(set) var entries = [UUID: Entry]()
    private(set) var folders = Set<String>()
    private var folderNames = [UUID: String]()
    private(set) var slots = [String: WikiSlot]()

    static func record(for page: LibraryFormat.Page) -> String {
        Policy.originals + separator + dot + page.version.uuidString + recordSuffix
    }

    private static func path(_ parts: [String]) -> String {
        ([LibraryFormat.wiki] + parts).joined(separator: separator)
    }

    static func directory(_ parts: [String]) throws -> String {
        var length = LibraryFormat.wiki.utf8.count
        for part in parts {
            length += separator.utf8.count + part.utf8.count
            guard length < Int(PATH_MAX), part.utf8.count <= Int(NAME_MAX), !part.hasPrefix(dot),
                  try Organization.folderName(part) == part else { throw invalidPath }
        }
        return path(parts)
    }

    static func withoutExtension(_ title: String) -> String {
        guard let suffix = extensions.first(where: { title.lowercased().hasSuffix($0) }),
              title.count > suffix.count else { return title }
        return String(title.dropLast(suffix.count)).clean
    }

    private static func base(_ title: String) -> String {
        let scalars = withoutExtension(title).precomposedStringWithCanonicalMapping.unicodeScalars
        let name = scalars.map { allowed.contains($0) ? String($0) : substitute }.joined()
        return name.hasPrefix(dot) || name.isEmpty ? substitute + name : name
    }

    private static func stem(_ base: String, _ ordinal: Int) -> String {
        let suffix = ordinal == ordinals.lowerBound ? "" : " (\(ordinal))"
        var prefix = String(base.prefix(maxStem - suffix.count))
        while prefix.utf8.count + suffix.utf8.count + assets.utf8.count > Int(NAME_MAX) { prefix.removeLast() }
        return (prefix.clean.isEmpty ? substitute : prefix.clean) + suffix
    }

    init(_ manifest: LibraryFormat.Manifest, previous: WikiLayout? = nil,
         policy: ImageMovePolicy = .move) throws {
        guard manifest.hierarchical else { throw LibraryFormat.invalid }
        let tree = try Organization.Tree(manifest.hierarchy)
        var routes = [UUID: [String]]()
        var used = Set<String>()
        for row in manifest.hierarchy {
            try Task.checkCancellation()
            if let prior = previous?.folderNames[row.id], prior != row.name,
               Organization.key(prior) == Organization.key(row.name) { throw Self.caseOnly }
            folderNames[row.id] = row.name
            var chain = [String]()
            var next: UUID? = row.id
            var length = 0
            while let id = next, let node = tree.byID[id] {
                length += node.name.utf8.count + Self.separator.utf8.count
                guard length < Int(PATH_MAX) else { throw Self.invalidPath }
                chain.append(node.name)
                next = node.parentID
            }
            let route = Array(chain.reversed())
            let path = try Self.directory(route)
            routes[row.id] = route
            folders.insert(path)
            used.insert(Organization.key(path))
        }

        // Existing names win over new arrivals even if the latter sort first.
        var resident = [LibraryFormat.Page](), incoming = [LibraryFormat.Page]()
        var pinned = [UUID: [String]]()
        for page in manifest.documents {
            let old = previous?.entries[page.id]
            let current = manifest.wikiSlots?[page.id.uuidString]
            let ordinal = old?.slot.ordinal ?? current?.ordinal ?? Self.ordinals.lowerBound
            let unchanged = old.map {
                $0.folder == (page.folderID.flatMap { routes[$0] } ?? []) &&
                $0.stem == Self.stem(Self.base(page.title), ordinal)
            } ?? (previous == nil)
            if unchanged { resident.append(page) } else { incoming.append(page) }
            let pin = unchanged ? current?.retained : (policy == .keep ? old?.location : nil)
            if let pin, page.sources.contains(where: { NoteImage.isImage($0.name) }) {
                let path = try Self.directory(pin)
                guard used.insert(Organization.key(path)).inserted else { throw Self.collision }
                pinned[page.id] = pin
            }
        }
        var nextOrdinal = [String: Int]()
        for page in resident + incoming {
            try Task.checkCancellation()
            if let id = page.folderID { try tree.require(id) }
            let route = page.folderID.flatMap { routes[$0] } ?? []
            let base = Self.base(page.title)
            let old = previous?.entries[page.id]
            let slot = manifest.wikiSlots?[page.id.uuidString]
            let same = old.map { $0.folder == route && $0.stem == Self.stem(base, $0.slot.ordinal) } ?? (previous == nil)
            let group = Organization.key(Self.path(route + [Self.stem(base, Self.ordinals.lowerBound)]))
            var ordinal = (same ? slot?.ordinal : nil) ?? nextOrdinal[group] ?? Self.ordinals.lowerBound
            while true {
                guard Self.ordinals.contains(ordinal) else { throw Self.collision }
                let stem = Self.stem(base, ordinal)
                let home = route + [stem + Self.assets]
                let key = Organization.key(Self.path(home))
                let file = Organization.key(Self.path(route + [stem + Self.markdown]))
                let own = pinned[page.id] == home
                if !used.contains(file), own || !used.contains(key) {
                    var value = WikiSlot(ordinal: ordinal, retained: own ? nil : pinned[page.id])
                    if let old, policy == .keep, old.home != home, value.retained == nil, old.location != home,
                       page.sources.contains(where: { NoteImage.isImage($0.name) }) {
                        let retained = Organization.key(old.images)
                        guard used.insert(retained).inserted else { throw Self.collision }
                        value.retained = old.location
                    }
                    try value.validate()
                    let entry = Entry(folder: route, stem: stem, slot: value)
                    guard entry.markdownPath.utf8.count < Int(PATH_MAX) else { throw Self.invalidPath }
                    if let old, old.markdownPath != entry.markdownPath,
                       Organization.key(old.markdownPath) == Organization.key(entry.markdownPath) { throw Self.caseOnly }
                    entries[page.id] = entry
                    if ordinal != Self.ordinals.lowerBound || value.retained != nil { slots[page.id.uuidString] = value }
                    used.insert(file)
                    used.insert(key)
                    if !same || slot == nil { nextOrdinal[group] = ordinal + 1 }
                    break
                }
                ordinal += 1
            }
        }
    }
}

extension LibraryFormat.Manifest {
    mutating func arrangeWiki(in folder: LibraryFiles, policy: ImageMovePolicy = .move) throws {
        guard hierarchical else { return }
        let slots = try WikiLayout(self, previous: folder.layout, policy: policy).slots
        wikiSlots = slots.isEmpty ? nil : slots
    }
}
