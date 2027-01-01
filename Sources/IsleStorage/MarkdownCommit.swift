import Darwin
import Foundation
import IsleCore

extension MarkdownVolume {
    /// The read-only migration preview and the native writer render the same
    /// relative paths. A preview counts each file and releases its bytes at once.
    static func project(_ next: Format.Manifest, layout: WikiLayout, previous: MarkdownVolume? = nil,
                        pageData: (String) throws -> Data?, original: (String, Int) throws -> Data,
                        emit: (Data, String) throws -> Void) throws {
        let old = Dictionary(uniqueKeysWithValues: (previous?.manifest.documents ?? []).map { ($0.id, $0) })
        var paths = Set<String>()
        var total = 0
        func put(_ bytes: Data, _ path: String) throws {
            guard paths.insert(path).inserted else { throw Rule.duplicate }
            total += bytes.count
            guard total <= Policy.maxLibrary else { throw WikiLayout.tooLarge }
            try emit(bytes, path)
        }
        try put(Rule.encoded(Rule.Marker(id: next.id, name: next.name)), Policy.manifest)
        let index = try Organization.Tree(next.hierarchy)
        guard index.folders.count <= MarkdownDisk.Rule.folders else { throw MarkdownDisk.Rule.limit }
        for (order, row) in next.hierarchy.enumerated() {
            var parts = [row.name]
            var parent = row.parentID
            while let id = parent, let node = index.byID[id] {
                parts.append(node.name)
                parent = node.parentID
            }
            guard parts.count <= MarkdownDisk.Rule.depth,
                  !row.name.lowercased().hasSuffix(WikiLayout.assets),
                  !row.name.lowercased().hasSuffix(MarkdownDisk.Rule.placeholder) else { throw Rule.unsupported }
            let path = try WikiLayout.directory(parts.reversed())
            try put(Data(row.id.uuidString.utf8), path + Rule.separator + Rule.anchor)
            try put(Rule.encoded(Rule.Record(profile: row.profile, order: order)), Rule.record(row.id))
        }

        // Adding or renaming one article can resolve labels in an unchanged one.
        var targets = [String: [UUID]]()
        for page in next.documents {
            try Task.checkCancellation()
            targets[Organization.key(page.title), default: []].append(page.id)
        }
        var keys = Set<String>()
        var readback = next
        var bindingsChanged = false
        for (offset, page) in next.documents.enumerated() {
            try Task.checkCancellation()
            guard let entry = layout.entries[page.id], let bytes = try pageData(page.path)
            else { throw Rule.invalid }
            let header = try previous?.headers[page.id] ?? MarkdownHeader(page.recoveryHeader ?? "")
            let path: String
            if let prior = old[page.id], let original = previous?.paths[page.id],
               prior.title == page.title, prior.folderID == page.folderID,
               (original as NSString).deletingLastPathComponent == (entry.markdownPath as NSString).deletingLastPathComponent {
                path = original
            } else {
                path = entry.markdownPath
            }
            guard keys.insert(Organization.key(path)).inserted else { throw Rule.duplicate }
            let body = try page.body(in: bytes)
            var rendered = body
            var pictures = [String: Format.Original]()
            if !body.isEmpty {
                // The native writer applies the original header below. Never
                // render a recovery header into the editable body as well.
                var content = page
                content.recoveryHeader = nil
                let result = try entry.render(content, bytes: bytes) { try original($0, Policy.maxRecord) }
                guard let visible = String(data: result.markdown, encoding: .utf8) else { throw Rule.invalid }
                rendered = visible
                pictures = result.pictures
                if !pictures.isEmpty {
                    let parent = (entry.images as NSString).deletingLastPathComponent
                    guard parent == Format.wiki || layout.folders.contains(parent) else {
                        Policy.logger.warning("Rejected Markdown image location outside the projected folder tree")
                        throw MarkdownDisk.Rule.retainedImages
                    }
                }
                for (destination, image) in pictures {
                    let data = try original(image.path, Policy.maxBytes)
                    guard Format.sha(data) == image.digest else { throw Rule.conflict }
                    try put(data, destination)
                }
            }
            let text = try header.render(id: page.id, tags: page.tags ?? [], body: rendered)
            let check = try MarkdownHeader(text)
            guard check.id == page.id, check.tags == (page.tags ?? []), check.body.utf8.elementsEqual(rendered.utf8)
            else { throw Rule.invalid }
            var record = Rule.Record(sources: page.sources.isEmpty ? nil : page.sources,
                                     attributes: page.attributes, references: page.references, position: page.position,
                                     slot: next.wikiSlots?[page.id.uuidString])
            if let previous, let prior = old[page.id], prior.path == page.path {
                let derived = previous.inferred[page.id] ?? []
                var stored = (page.references ?? [:]).filter {
                    !derived.contains($0.key) || prior.references?[$0.key] != $0.value
                }
                // The active manifest excludes code examples. A metadata-only
                // write must not erase a historical binding still in the text.
                if let historical = previous.records[page.id]?.references {
                    let inactive = historical.filter {
                        $0.value != page.id && prior.references?[$0.key] == nil && page.references?[$0.key] == nil
                    }
                    for label in try WikiLinks.storedLabels(in: body, matching: Set(inactive.keys)) {
                        stored[label] = inactive[label]
                    }
                }
                guard stored.count <= Policy.maxReferences else { throw WikiLinks.tooMany }
                record.references = stored.isEmpty ? nil : stored
            }
            let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if page.title != stem {
                record.displayTitle = page.title
                record.stem = stem
            }
            // Validate the emitted body and its sidecar together before a file
            // transaction starts. Never consult an old on-disk image as a fallback.
            let decoded = try decodeImages(check.body, path: path, record: record) { location, item in
                guard pictures[location]?.digest == item.digest else {
                    Policy.logger.warning("Rejected native Markdown projection with a missing picture")
                    throw Rule.imageConflict
                }
            }
            guard decoded.utf8.elementsEqual(body.utf8) else {
                Policy.logger.warning("Rejected native Markdown projection with a changed image link")
                throw Rule.imageConflict
            }
            var links = try bindings(in: decoded, id: page.id, record: record, targets: targets)
            if links.count > Policy.maxReferences, previous?.deferredInference.contains(page.id) == true,
               old[page.id]?.digest == page.digest {
                // Keep existing, unchanged articles editable. New overflows
                // (including those due to a newly resolved title) still fail.
                links = links.filter { record.references?[$0.key] != nil }
            }
            guard links.count <= Policy.maxReferences else {
                Policy.logger.warning("Rejected native Markdown projection over the link limit")
                throw WikiLinks.tooMany
            }
            if links != (page.references ?? [:]) {
                readback.documents[offset].references = links.isEmpty ? nil : links
                bindingsChanged = true
            }
            try put(Data(text.utf8), path)
            if !record.empty {
                record.owner = page.folderID
                try put(Rule.encoded(record), Rule.record(page.id))
            }
        }
        // A single new title can also push many small articles over the
        // aggregate manifest limit. Leave the emitted sidecars unchanged.
        if bindingsChanged { _ = try readback.encoded() }
    }

    /// Prepare every output before touching user-visible files. Reuse the
    /// swap/verify/rollback transaction, including for removed identities.
    func publish(_ next: Format.Manifest, rootFD: Int32, verifyRoot: () throws -> Void) throws {
        guard pending.isEmpty else { throw Rule.unconfirmed }
        let layout = try WikiLayout(next)
        var output = [String: Data]()
        try Self.project(next, layout: layout, previous: self,
                         pageData: { staged[$0] ?? canonical[$0] },
                         original: { try readResource($0, limit: $1) }) { data, path in
            output[path] = data
        }

        let transaction = try WikiFileTransaction(rootFD: rootFD, native: true)
        var previous = inventory.files.mapValues(Format.sha)
        var expected = Set(inventory.files.keys)
        var unchanged = inventory.stamps
        var imagesToVerify = Set<String>()
        previous.merge(pictures) { current, _ in current }
        // An externally removed note may still have metadata. Preserve it for
        // a later explicit reattachment, never give it to a same-name file.
        let existingDirectories = Set(directories.values)
        for id in records.keys where paths[id] == nil && !existingDirectories.contains(id) {
            let path = Rule.record(id)
            guard output[path] == nil else { throw Rule.duplicate }
            previous[path] = nil
        }
        let removed = Set(directories.keys).subtracting(layout.folders)
        let images = Set(pictures.keys.map { ($0 as NSString).deletingLastPathComponent })
        if !removed.isEmpty {
            let nested = images.filter { removed.contains(($0 as NSString).deletingLastPathComponent) }
            try transaction.prepareFolderRemoval(removed.union(nested), withdrawing: Set(previous.keys).subtracting(output.keys))
        }
        for path in layout.folders { try transaction.ensureDirectory(path) }
        for (path, data) in output.sorted(by: { $0.key < $1.key }) {
            let before = previous.removeValue(forKey: path)
            if !expected.contains(path) {
                if (path as NSString).deletingLastPathComponent.hasSuffix(WikiLayout.assets) {
                    imagesToVerify.insert(path)
                } else {
                    expected.insert(path)
                }
            }
            if let before, before == Format.sha(data) {
                try transaction.preserve(path, digest: before)
            } else {
                if before != nil { try disk.requireUnchanged(path, since: inventory, resource: resourceStamps[path]) }
                unchanged[path] = nil
                try transaction.write(data, to: path, replacing: before)
            }
        }
        for (path, digest) in previous {
            try disk.requireUnchanged(path, since: inventory, resource: resourceStamps[path])
            try transaction.withdraw(path, digest: digest)
            expected.remove(path)
        }
        try verifyRoot()
        var stagedDisk = disk
        stagedDisk.transactionFiles = transaction.rollbackPaths
        do {
            try stagedDisk.verifyProjection(files: expected, folders: layout.folders, unchanged: unchanged, since: inventory)
            for path in imagesToVerify {
                try stagedDisk.verifyResource(path, prior: resourceStamps[path])
            }
            var checked = Set<String>()
            for page in next.documents {
                for item in page.sources where checked.insert(item.path).inserted {
                    guard checked.count <= MarkdownDisk.Rule.originals else { throw MarkdownDisk.Rule.limit }
                    try item.validate()
                    try stagedDisk.verifyResource(item.path, prior: resourceStamps[item.path])
                }
            }
            for path in stagedDisk.transactionFiles { try stagedDisk.requireResident(path) }
        } catch {
            Policy.logger.warning("Markdown projection changed before commit, retaining external changes")
            throw error
        }
        try transaction.verify()
        try verifyRoot()
        try Task.checkCancellation()
        transaction.finish(removing: [:], directories: removed.union(images))
        Policy.logger.info("Markdown commit verified, documents: \(next.documents.count, privacy: .public)")
    }
}
