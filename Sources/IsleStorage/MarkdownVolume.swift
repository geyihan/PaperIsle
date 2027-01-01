import Foundation
import IsleCore
import OSLog

/// A manifest is a transient adapter for the existing validation, snapshot,
/// export and search contracts. It is never serialized into the user's folder.
final class MarkdownVolume {
    typealias Rule = MarkdownPolicy
    typealias Format = LibraryFormat
    let disk: MarkdownDisk
    let inventory: MarkdownDisk.Inventory
    let proof: String
    let marker: Rule.Marker
    var manifest: Format.Manifest
    private(set) var canonical: [String: Data] = [:]
    private(set) var paths: [UUID: String] = [:]
    private(set) var headers: [UUID: MarkdownHeader] = [:]
    private(set) var pending: [UUID: String] = [:]
    private(set) var directories: [String: UUID] = [:]
    private(set) var records: [UUID: Rule.Record] = [:]
    private(set) var pictures: [String: String] = [:]
    private(set) var resourceStamps: [String: MarkdownDisk.ResourceStamp] = [:]
    private(set) var missing = Set<UUID>()
    private(set) var inferred = [UUID: Set<String>]()
    private(set) var deferredInference = Set<UUID>()
    var staged: [String: Data] = [:]

    func readResource(_ path: String, limit: Int) throws -> Data {
        try disk.read(path, limit: limit) { stamp in
            guard resourceStamps[path] == nil else { return }
            guard resourceStamps.count < MarkdownDisk.Rule.resourcesDuringReplacement else { throw MarkdownDisk.Rule.limit }
            resourceStamps[path] = stamp
        }
    }

    private static func tree(_ inventory: MarkdownDisk.Inventory, id: UUID) throws
        -> (folders: [String: UUID], unbound: [UUID: String], proof: String) {
        var folders = [String: UUID](), pending = [UUID: String]()
        var seen = Set([id])
        var signatures = [id.uuidString]
        for path in inventory.folders.keys.sorted() {
            guard let resource = inventory.folders[path] else { throw Rule.invalid }
            signatures += [path, resource]
            if path == Rule.root || path == Format.wiki { continue }
            let key: UUID
            if let bytes = inventory.files[path + Rule.separator + Rule.anchor] {
                guard let raw = String(data: bytes, encoding: .utf8),
                      let value = UUID(uuidString: raw), raw == value.uuidString else { throw Rule.invalid }
                key = value
            } else {
                key = try Rule.identifier([id.uuidString, path, resource])
                pending[key] = path
            }
            guard seen.insert(key).inserted else { throw Rule.duplicate }
            signatures.append(key.uuidString)
            folders[path] = key
        }
        return (folders, pending, Format.sha(try JSONEncoder().encode(signatures)))
    }

    private static func rows(_ directories: [String: UUID]) throws -> [LibraryFolder] {
        try directories.map { path, id in
            let parent = (path as NSString).deletingLastPathComponent
            guard parent == Format.wiki || directories[parent] != nil else { throw Rule.invalid }
            return LibraryFolder(id: id, name: (path as NSString).lastPathComponent, parentID: directories[parent])
        }
    }

    init(disk: MarkdownDisk, marker: Rule.Marker, grant: MCPAccess.Grant? = nil) throws {
        self.disk = disk
        self.marker = marker
        var allowed: Set<String>?
        if let grant {
            guard grant.id == marker.id, let expected = grant.directoryProof else { throw Rule.staleGrant }
            let preliminary = try Self.tree(disk.inventory(anchorsOnly: true), id: marker.id)
            guard preliminary.proof == expected, preliminary.unbound.isEmpty else { throw Rule.staleGrant }
            if let ids = try MCPAccess.visibleFolders(grant.folderIDs, in: Self.rows(preliminary.folders)) {
                allowed = Set(preliminary.folders.compactMap { ids.contains($0.value) ? $0.key : nil })
            }
        }
        let scan = try disk.inventory(allowedFolders: allowed)
        guard let bytes = scan.files[Policy.manifest], bytes == (try Rule.encoded(marker)),
              marker.schema == Rule.schema else { throw Rule.invalid }
        let tree = try Self.tree(scan, id: marker.id)
        if let grant, tree.proof != grant.directoryProof { throw Rule.staleGrant }
        inventory = scan
        proof = tree.proof
        directories = tree.folders
        pending = tree.unbound
        var fingerprints = [tree.proof]
        for path in scan.files.keys.sorted() {
            guard let bytes = scan.files[path] else { throw Rule.invalid }
            fingerprints += [path, Format.sha(bytes)]
            // The editor uses the disk timestamp as part of its document
            // snapshot. An identical-byte atomic replacement also invalidates it.
            if let date = scan.modified[path] {
                fingerprints.append(String(date.timeIntervalSinceReferenceDate.bitPattern))
            }
        }
        manifest = Format.Manifest(schema: Policy.hierarchicalSchema, id: marker.id, name: marker.name,
                                   revision: try Rule.identifier(fingerprints), documents: [], folders: [])
        try rebuild(restricted: allowed != nil)
        guard grant == nil || pending.isEmpty else { throw Rule.unconfirmed }
    }

    private func rebuild(restricted: Bool) throws {
        for (path, bytes) in inventory.files where path.hasPrefix(Rule.metadata + Rule.separator) {
            guard let id = Rule.recordID((path as NSString).lastPathComponent),
                  let record = try? JSONDecoder().decode(Rule.Record.self, from: bytes),
                  try Rule.encoded(record) == bytes, !record.empty else { throw Rule.invalid }
            records[id] = record
        }
        var rows = try Self.rows(directories)
        for i in rows.indices {
            if let record = records[rows[i].id] {
                guard record.sources == nil, record.owner == nil, record.position == nil,
                      record.attributes == nil, record.references == nil, record.slot == nil,
                      record.displayTitle == nil, record.stem == nil else { throw Rule.invalid }
                if let order = record.order, !(0..<MarkdownDisk.Rule.folders).contains(order) { throw Rule.invalid }
                rows[i].profile = record.profile
            }
        }
        manifest.folders = rows.sorted {
            let left = records[$0.id]?.order ?? Int.max, right = records[$1.id]?.order ?? Int.max
            return left != right ? left < right : $0.id.uuidString < $1.id.uuidString
        }
        var seen = Set(directories.values)
        seen.insert(marker.id)
        var files = [(String, UUID, String, UUID?, MarkdownHeader)]()
        for path in inventory.modified.keys.sorted() {
            try Task.checkCancellation()
            guard let bytes = inventory.files[path], let text = String(data: bytes, encoding: .utf8) else { throw Rule.invalid }
            let header = try MarkdownHeader(text)
            let folder = directories[(path as NSString).deletingLastPathComponent]
            let id: UUID
            if let stable = header.id {
                id = stable
            } else {
                // Candidates never inherit an old ID, even at the exact old path.
                id = try Rule.identifier([marker.id.uuidString, path, Format.sha(bytes)])
                pending[id] = path
            }
            guard seen.insert(id).inserted else { throw Rule.duplicate }
            let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let record = records[id]
            guard record?.order == nil, record?.profile == nil,
                  record?.references?.count ?? 0 <= Policy.maxReferences,
                  record?.sources?.count ?? 0 <= Policy.maxFiles else { throw Rule.invalid }
            if restricted, let record, record.owner != folder { throw Rule.staleGrant }
            let title = record?.stem == stem ? record?.displayTitle ?? stem : stem
            try Format.validateName(title)
            paths[id] = path
            headers[id] = header
            files.append((path, id, title, folder, header))
        }
        // Build a lookup once per scan. External editors can add a Wiki link
        // without rewriting any sidecar. A manual or dangling ID wins over a
        // title match, including when a different file reuses the old title.
        var targets = [String: [UUID]]()
        for (_, id, title, _, _) in files where pending[id] == nil {
            targets[Organization.key(title), default: []].append(id)
        }
        var slots = [String: WikiSlot]()
        var total = 0
        for (path, id, title, folder, header) in files {
            try Task.checkCancellation()
            guard let modified = inventory.modified[path] else { throw Rule.invalid }
            let record = records[id] ?? Rule.Record()
            var sources = [Source]()
            for item in record.sources ?? [] {
                try item.validate()
                sources.append(Source(id: item.id, name: item.name, digest: item.digest, segments: []))
            }
            let body = try Self.decodeImages(header.body, path: path, record: record) { location, item in
                let bytes = try readResource(location, limit: Policy.maxBytes)
                guard Format.sha(bytes) == item.digest else { throw Rule.conflict }
                pictures[location] = item.digest
            }
            var links = try Self.bindings(in: body, id: id, record: record, targets: restricted ? nil : targets) {
                inferred[id, default: []].insert($0)
            }
            // A parser change can expose more links in an existing file than
            // the manifest permits. Never choose an arbitrary subset by order.
            if links.count > Policy.maxReferences {
                links = links.filter { record.references?[$0.key] != nil }
                inferred[id] = nil
                deferredInference.insert(id)
                Policy.logger.warning("Skipped automatic Markdown references over the per-document limit")
            }
            let document = Document(id: id, title: title, body: body, modified: modified,
                                    sources: sources, folderID: folder, tags: header.tags,
                                    attributes: record.attributes ?? [:], references: links,
                                    position: record.position)
            try NoteImage.requireSources(in: document)
            let bytes = try Format.Page.markdown(document)
            total += bytes.count
            guard total <= Policy.maxLibrary else { throw WikiLayout.tooLarge }
            // Publication records are immutable. Reopening the same article
            // must reproduce its version, while changed bytes need a new path.
            let version = try Rule.identifier([id.uuidString, Format.sha(bytes)])
            var page = Format.Page(document, markdown: bytes, version: version)
            page.sources = record.sources ?? []
            guard canonical.updateValue(bytes, forKey: page.path) == nil else { throw Rule.duplicate }
            manifest.documents.append(page)
            if let slot = record.slot { slots[id.uuidString] = slot }
        }
        manifest.wikiSlots = slots.isEmpty ? nil : slots
        try manifest.validate()
        let ids = Set(paths.keys)
        missing = Set(manifest.documents.flatMap { Array(($0.references ?? [:]).values) }).subtracting(ids)
    }

    /// The projected bytes must resolve the same way as an unrestricted reopen.
    /// A restricted reader supplies no title lookup and keeps only explicit links.
    static func bindings(in body: String, id: UUID, record: Rule.Record, targets: [String: [UUID]]?,
                         didInfer: (String) -> Void = { _ in }) throws -> [String: UUID] {
        var links = [String: UUID]()
        for name in try WikiLinks.counts(in: body).keys {
            if let prior = record.references?[name] {
                links[name] = prior
            } else if let matches = targets?[Organization.key(name)], matches.count == 1,
                      let target = matches.first, id != target {
                links[name] = target
                didInfer(name)
            }
        }
        return links
    }

    /// Use the actual article path, including names retained after external edits.
    static func decodeImages(_ body: String, path: String, record: Rule.Record,
                             verify: (String, Format.Original) throws -> Void) throws -> String {
        let parts = (path as NSString).deletingLastPathComponent.components(separatedBy: Rule.separator)
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let slot = record.slot ?? WikiSlot(ordinal: WikiLayout.ordinals.lowerBound)
        try slot.validate()
        let entry = WikiLayout.Entry(folder: Array(parts.dropFirst()), stem: stem, slot: slot)
        var owned = [String: Format.Original]()
        for source in record.sources ?? [] where NoteImage.isImage(source.name) {
            owned[try entry.imageLink(source)] = source
        }
        guard !owned.isEmpty else { return body }
        return try NoteImage.rewriting(body, matches: { owned[$0] != nil }) { link in
            guard let item = owned[link] else { throw Rule.invalid }
            try verify(entry.images + Rule.separator + entry.imageName(item), item)
            return MarkdownDisk.Rule.parent + Rule.separator + item.path
        }
    }
}
