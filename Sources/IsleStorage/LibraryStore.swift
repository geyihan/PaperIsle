import Foundation
import OSLog
import IsleCore

/// Storage is synchronous. The app calls this layer on a background executor.
package enum LibraryStore: LibraryReading, DocumentWriting {
    private typealias Format = LibraryFormat

    package static func create(at root: URL, name: String, hierarchical: Bool = false) throws -> Library {
        try logged(.create) {
            let name = name.clean
            try Format.validateName(name)
            var manifest = Format.Manifest(id: UUID(), name: name, revision: UUID(), documents: [])
            if hierarchical {
                manifest.schema = Policy.hierarchicalSchema
                manifest.folders = []
            }
            let folder = try LibraryFiles(root, writing: true, fresh: true)
            try folder.publish(manifest.encoded(), replacing: nil)
            return Library(id: manifest.id, name: name, revision: manifest.revision, root: root, documents: [], hierarchical: hierarchical)
        }
    }

    /// Explicit opt-in. Existing libraries are never rewritten when opening.
    package static func createMarkdown(at root: URL, name: String) throws -> Library {
        try logged(.create) {
            let name = name.clean
            try Format.validateName(name)
            let folder = try LibraryFiles(root, writing: true, fresh: true)
            try folder.createMarkdown(.init(id: UUID(), name: name))
            return try Snapshot(folder).library(at: root)
        }
    }

    static func reopenConfirmed(_ folder: LibraryFiles, at root: URL) throws -> Library {
        try Snapshot(folder).library(at: root)
    }

    static func directoryProof(for library: Library) throws -> String? {
        guard library.markdownNative else { return nil }
        let folder = try LibraryFiles(publication: library.root)
        _ = try Snapshot.openManifest(folder, expecting: library)
        guard let volume = folder.markdown, volume.pending.isEmpty else { throw MarkdownPolicy.unconfirmed }
        return volume.proof
    }

    package static func load(at root: URL) throws -> Library {
        try logged(.load) {
            try Snapshot(LibraryFiles(root)).library(at: root)
        }
    }

    /// Preserve the LibraryReading witness for clients without a known mount.
    package static func loadSelection(at root: URL, ids: Set<UUID>) throws -> Library {
        try loadSelection(at: root, ids: ids, expectedLibraryID: nil)
    }

    package static func loadSelection(in library: Library, ids: Set<UUID>) throws -> Library {
        try readSelection(at: library.root, ids: ids, expectedLibraryID: library.id, comparing: library)
    }

    /// Check a known mount before reading content. Native Markdown revisions
    /// cover the entire directory. Only requested documents enter the result.
    package static func loadSelection(at root: URL, ids: Set<UUID>, expectedLibraryID: UUID? = nil) throws -> Library {
        try readSelection(at: root, ids: ids, expectedLibraryID: expectedLibraryID, comparing: nil)
    }

    private static func readSelection(at root: URL, ids: Set<UUID>, expectedLibraryID: UUID?,
                                      comparing prior: Library?) throws -> Library {
        try logged(.load) {
            guard !ids.isEmpty, ids.count <= Policy.maxTopics else { throw Format.invalid }
            let folder = try LibraryFiles(root)
            var snapshot = try Snapshot(folder, selection: ids, expectedLibraryID: expectedLibraryID)
            if let prior { try snapshot.matchIndex(of: prior, ids: ids) }
            try folder.verifyDirectories()
            return snapshot.library(at: root)
        }
    }

    /// Revalidate the grant before opening document data under the same shared lock.
    static func loadAuthorized(_ grant: MCPAccess.Grant, preview: Library? = nil) throws -> Library {
        try logged(.load) {
            let folder = try LibraryFiles(publication: grant.url)
            folder.authorize(grant)
            let snapshot = try Snapshot(folder, authorization: grant) { manifest, _ in
                guard let preview, folder.markdown == nil else { return }
                guard manifest.revision == preview.revision, manifest.name == preview.name,
                      manifest.hierarchy == preview.folders,
                      manifest.documents.elementsEqual(preview.documents, by: {
                          $0.id == $1.id && $0.folderID == $1.folderID
                      }) else { throw Format.changed }
            }
            try folder.verifyDirectories()
            return snapshot.library(at: grant.url)
        }
    }

    /// Resolve a single manifest-owned attachment under the same lock as its
    /// document. Never resolve a URL supplied by Markdown or the MCP client.
    /// Only a stale caller revision returns nil. All other failures throw.
    package static func loadAuthorizedImage(_ grant: MCPAccess.Grant, document: UUID, source: UUID,
                                            revision: UUID?) throws -> AuthorizedImage? {
        try logged(.loadImage) {
            guard grant.imagePreviews else { throw Format.invalid }
            try Task.checkCancellation()
            let folder = try LibraryFiles(publication: grant.url)
            folder.authorize(grant)
            var (_, manifest) = try Snapshot.openManifest(folder, expecting: nil)
            try manifest.restrictForReading(grant)
            if let revision, revision != manifest.revision { return nil }
            guard let page = manifest.documents.first(where: { $0.id == document }),
                  let original = page.sources.first(where: { $0.id == source }),
                  NoteImage.isImage(original.name) else { throw Format.invalid }
            // Also validates the displayed Markdown and .assets files in hierarchical libraries.
            _ = try page.body(in: folder.read(page.path, limit: Policy.maxRecord))
            try Task.checkCancellation()
            let bytes = try folder.read(original.path, limit: Policy.maxBytes)
            guard Format.sha(bytes) == original.digest else { throw Format.changed }
            try folder.verifyDirectories()
            return AuthorizedImage(revision: manifest.revision, name: original.name, bytes: bytes)
        }
    }

    /// Moving a document out of a subtree changes the manifest without changing the grant.
    /// Re-open just the manifest before replying, never re-extracting the attachments.
    static func verifyAuthorized(_ grant: MCPAccess.Grant, revision: UUID) throws {
        let folder = try LibraryFiles(publication: grant.url)
        folder.authorize(grant)
        let (_, manifest) = try Snapshot.openManifest(folder, expecting: nil)
        guard manifest.revision == revision else { throw Format.changed }
        _ = try grant.scope(in: manifest)
        try folder.verifyDirectories()
    }

    /// UI inspection is advisory. The committing operation re-reads the selected bytes.
    package static func inspectImport(_ url: URL) throws -> Int {
        let bytes = try readInput(url)
        _ = try Format.segments(bytes, ext: url.pathExtension.lowercased())
        return bytes.count
    }

    package static func importDigest(_ url: URL) throws -> String {
        Format.sha(try readInput(url))
    }

    private static func readInput(_ file: URL) throws -> Data {
        try Format.validateName(file.lastPathComponent, file: true)
        let bytes = try LibraryFiles.readImport(file)
        guard bytes.starts(with: Format.pdfMagic) == (file.pathExtension.lowercased() == Policy.pdfExtension) else {
            throw Problem("文件扩展名与内容不符，无法按指定格式导入。")
        }
        return bytes
    }

    package static func upgradeLayout(in library: Library) throws -> Library {
        try logged(.upgradeLayout) {
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            guard !snapshot.manifest.hierarchical else { return library }
            snapshot.manifest.schema = Policy.hierarchicalSchema
            return try snapshot.commitOrganization(in: library, to: folder)
        }
    }

    package static func imageMoves(_ change: LibraryChange, in library: Library) throws -> [ImageMovePreview] {
        try previewMoves(in: library, editing: nil) { try $0.apply(change) }
    }

    package static func imageMoves(_ document: Document, in library: Library,
                                   removing ids: Set<UUID> = []) throws -> [ImageMovePreview] {
        guard let existing = library.documents.first(where: { $0.id == document.id }) else { return [] }
        guard ids.isSubset(of: Set(existing.sources.map(\.id))) else { throw Format.changed }
        var proposed = document
        proposed.title = document.title.clean
        try Format.validateName(proposed.title)
        proposed.sources = existing.sources.filter { !ids.contains($0.id) }
        return try previewMoves(in: library, editing: proposed) { next in
            guard let index = next.documents.firstIndex(where: { $0.id == proposed.id }) else { throw Format.changed }
            next.documents[index] = Format.Page(proposed, markdown: Data())
        }
    }

    private static func previewMoves(in library: Library, editing: Document?,
                                     change: (inout Format.Manifest) throws -> Void) throws -> [ImageMovePreview] {
        guard library.hierarchical else { return [] }
        let folder = try LibraryFiles(library.root)
        var (_, next) = try Snapshot.openManifest(folder, expecting: library)
        guard let previous = folder.layout else { throw Format.changed }
        try change(&next)
        let plan = try WikiLayout(next, previous: previous)
        return try library.documents.compactMap { doc in
            try Task.checkCancellation()
            guard let old = previous.entries[doc.id], let new = plan.entries[doc.id], old.images != new.images,
                  !doc.sources.isEmpty else { return nil }
            let before = NoteImage.referenced(in: doc.body)
            guard !before.isEmpty else { return nil }
            if let editing, editing.id == doc.id {
                let kept = NoteImage.referenced(in: editing.body).intersection(editing.sources.compactMap(NoteImage.path(for:)))
                guard !kept.isDisjoint(with: before) else { return nil }
            }
            return ImageMovePreview(original: old.images, destination: new.images)
        }
    }

    package static func organize(_ change: LibraryChange, in library: Library,
                                 imagePolicy: ImageMovePolicy = .move,
                                 beforeCommit: (Library) throws -> Void = { _ in }) throws -> Library {
        try logged(.organize) {
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            try snapshot.manifest.apply(change)
            return try snapshot.commitOrganization(in: library, to: folder, imagePolicy: imagePolicy, beforeCommit: beforeCommit)
        }
    }

    package static func importFiles(_ files: [ImportFile], into library: Library, folderID: UUID? = nil,
                                    tags: [String] = [], collectPictures: Bool = false) throws -> Library {
        try logged(.importFiles) {
            guard !files.isEmpty, files.count <= Policy.maxBatchFiles else { throw Organization.importLimit }
            for file in files {
                if let expected = file.expectedDigest, !Format.validDigest(expected) { throw Format.invalid }
            }
            let labels = try Organization.tags(tags)
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            let batch = try MarkdownImageBatch(files: files, enabled: collectPictures, read: readInput)
            let primary = files.filter { !batch.consumed.contains($0.url) }
            let (targets, folders) = try Organization.importDestinations(primary.map(\.folders), below: folderID,
                                                                         in: snapshot.manifest.hierarchy)
            var seen = [UUID?: Set<String>]()
            for doc in snapshot.documents { seen[doc.folderID, default: []].formUnion(doc.sources.map(\.digest)) }
            var added = Set<String>()
            var newPages = [Format.Page]()
            var newDocs = [Document]()
            var batchBytes = batch.bytes
            for (file, target) in zip(primary, targets) {
                try Task.checkCancellation()
                let url = file.url
                let data = try batch.inputs[url] ?? readInput(url)
                if batch.inputs[url] == nil { batchBytes += data.count }
                guard batchBytes <= Policy.maxBatchBytes else { throw batchTooLarge }
                let digest = Format.sha(data)
                if let expected = file.expectedDigest, expected != digest {
                    throw Problem("预览后资料已发生变化，未提交本批内容。请重新检查。")
                }
                guard seen[target, default: []].insert(digest).inserted else {
                    if batch.articles[url] != nil {
                        try batch.checkDuplicate(url, against: snapshot.documents + newDocs, target: target, digest: digest)
                    }
                    continue
                }
                guard snapshot.documents.count + newDocs.count < Policy.maxTopics else { throw tooManyTopics }
                let stem = url.deletingPathExtension().lastPathComponent.clean
                let title = String((stem.isEmpty ? url.lastPathComponent : stem).prefix(Policy.maxName)).clean
                try Format.validateName(title)
                let article = batch.articles[url]
                var originals = [Source]()
                if let article, article.pictures.count == Policy.maxFiles {
                    // At the source limit use every slot for the actual pictures.
                    // The validated Markdown is already stored as editable body.
                    let imageSet = Set(article.pictures.compactMap { batch.inputs[$0].map(Format.sha) })
                    let duplicate: (Document) -> Bool = {
                        $0.folderID == target && $0.title == title && $0.body == article.text &&
                        imageSet == Set($0.sources.map(\.digest))
                    }
                    if snapshot.documents.contains(where: duplicate) || newDocs.contains(where: duplicate) { continue }
                } else {
                    originals.append(try snapshot.importSource(name: url.lastPathComponent, data: data, digest: digest, added: &added))
                }
                for picture in article?.pictures ?? [] {
                    guard let bytes = batch.inputs[picture] else { throw NoteImage.invalid }
                    originals.append(try snapshot.importSource(name: picture.lastPathComponent, data: bytes,
                                                                digest: Format.sha(bytes), added: &added))
                }
                let doc = Document(title: title, body: article?.text ?? "", sources: originals, folderID: target, tags: labels)
                let markdown = try Format.Page.markdown(doc)
                let page = Format.Page(doc, markdown: markdown)
                try snapshot.put(.init(staging: markdown), at: page.path)
                newPages.append(page)
                newDocs.append(doc)
            }
            guard !newPages.isEmpty else { return library }
            if folders != snapshot.manifest.hierarchy { snapshot.manifest.folders = folders }
            snapshot.manifest.documents.insert(contentsOf: newPages, at: 0)
            snapshot.documents.insert(contentsOf: newDocs, at: 0)
            snapshot.manifest.revision = UUID()
            snapshot.manifest.prepareForWrite()
            try snapshot.manifest.validate()
            try snapshot.manifest.arrangeWiki(in: folder)
            let manifest = try snapshot.manifest.encoded()
            try snapshot.addBlobs(added, to: folder)
            for page in newPages {
                try Task.checkCancellation()
                guard let data = snapshot.contents[page.path] else { throw Format.invalid }
                try folder.add(data.read(page.path), to: page.path)
            }
            try folder.verify(snapshot.contents)
            try Task.checkCancellation()
            try folder.publish(manifest, replacing: snapshot.originalManifest)
            Policy.logger.info("Imported \(newDocs.count) topics, \(batch.consumed.count) pictures, skipped \(primary.count - newDocs.count) duplicates")
            return try snapshot.published(folder, at: library.root)
        }
    }

    package static func save(_ document: Document, in library: Library, importing files: [URL] = [],
                             removing removedIDs: Set<UUID> = [], links: WikiLinks.Resolution = .automatic,
                             images: [NoteImage] = [], imagePolicy: ImageMovePolicy = .move) throws -> Library {
        try logged(.save) {
            var updated = document
            updated.title = updated.title.clean
            try Format.validateName(updated.title)
            updated.tags = try Organization.tags(updated.tags)
            try Details.validateAttributes(updated.attributes)
            guard images.count <= Policy.maxFiles, files.count <= Policy.maxFiles, updated.sources.count <= Policy.maxFiles,
                  removedIDs.count <= Policy.maxFiles else { throw tooManyFiles }
            try Format.checkBody(updated.body, hasSources: !updated.sources.isEmpty || !files.isEmpty)
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            try Organization.Tree(snapshot.manifest.hierarchy).require(updated.folderID)
            let existingIndex = snapshot.documents.firstIndex { $0.id == updated.id }
            let original = existingIndex.map { snapshot.documents[$0] }
            let metadataOnly = files.isEmpty && images.isEmpty && removedIDs.isEmpty &&
                original?.title == updated.title && original?.body.utf8.elementsEqual(updated.body.utf8) == true
            if !images.isEmpty {
                guard case .automatic = links, Set(images.map(\.digest)).count == images.count else { throw Format.invalid }
            }
            switch links {
            case .automatic:
                if let original, snapshot.volume != nil, metadataOnly {
                    // Native Markdown already resolved the current file under
                    // lock, including ambiguous names and deferred inference.
                    updated.references = original.references
                } else {
                    updated.references = try WikiLinks.bindings(for: updated, prior: original, in: snapshot.documents)
                }
            case .preserve:
                guard let existingIndex, let original, files.isEmpty, removedIDs.isEmpty,
                      original.references == updated.references, original.title == updated.title,
                      original.folderID == updated.folderID, original.tags == updated.tags,
                      original.body.utf8.elementsEqual(library.documents[existingIndex].body.utf8)
                else { throw Format.changed }
                updated.references = original.references
            case let .manual(change):
                guard let existingIndex, let original, files.isEmpty, removedIDs.isEmpty,
                      original.body.utf8.elementsEqual(library.documents[existingIndex].body.utf8)
                else { throw Format.changed }
                let plan = try WikiLinks.preview(change, sourceID: original.id, in: snapshot.library(at: library.root))
                guard document == plan.document, document.body.utf8.elementsEqual(plan.document.body.utf8)
                else { throw Format.changed }
                updated = plan.document
                Policy.logger.info("Verified manual link change, append \(plan.appended), occurrences \(plan.occurrences)")
            }
            updated.position = original?.folderID == updated.folderID ? original?.position : nil
            let previous = existingIndex.map { snapshot.manifest.documents[$0] }
            guard updated.sources == (original?.sources ?? []),
                  removedIDs.isSubset(of: Set(updated.sources.map(\.id))) else {
                throw Format.changed
            }
            if !removedIDs.isEmpty {
                for source in updated.sources where removedIDs.contains(source.id) {
                    if let path = NoteImage.path(for: source), NoteImage.used(path, in: updated.body) { throw NoteImage.inUse }
                }
                snapshot.detachSources(from: updated, removing: removedIDs)
                updated.sources.removeAll { removedIDs.contains($0.id) }
            }
            // Moving or tagging from the editor must not invalidate unchanged reading anchors either.
            if let i = existingIndex, metadataOnly {
                snapshot.manifest.documents[i].folderID = updated.folderID
                snapshot.manifest.documents[i].tags = updated.tags.isEmpty ? nil : updated.tags
                snapshot.manifest.documents[i].attributes = updated.attributes.isEmpty ? nil : updated.attributes
                snapshot.manifest.documents[i].references = updated.references.isEmpty ? nil : updated.references
                snapshot.manifest.documents[i].position = updated.position
                return try snapshot.commitOrganization(in: library, to: folder, imagePolicy: imagePolicy)
            }
            guard previous != nil || snapshot.documents.count < Policy.maxTopics else {
                throw tooManyTopics
            }
            var added = Set<String>()
            var digests = Set(updated.sources.map(\.digest))
            var batchBytes = 0
            for image in images {
                try image.validate()
                guard NoteImage.used(image.path, in: updated.body) else { throw NoteImage.invalid }
                batchBytes += image.bytes.count
                guard batchBytes <= Policy.maxBatchBytes else { throw batchTooLarge }
                if !digests.insert(image.digest).inserted {
                    guard updated.sources.contains(where: { NoteImage.path(for: $0) == image.path }) else { throw NoteImage.invalid }
                    continue
                }
                guard digests.count <= Policy.maxFiles else { throw tooManyFiles }
                let source = try snapshot.importSource(name: image.name, data: image.bytes, digest: image.digest, added: &added)
                updated.sources.append(source)
            }
            for file in files {
                let name = file.lastPathComponent
                let data = try readInput(file)
                batchBytes += data.count
                guard batchBytes <= Policy.maxBatchBytes else { throw batchTooLarge }
                let digest = Format.sha(data)
                guard digests.insert(digest).inserted else { continue }
                guard digests.count <= Policy.maxFiles else { throw tooManyFiles }
                let source = try snapshot.importSource(name: name, data: data, digest: digest, added: &added)
                updated.sources.append(source)
            }
            try NoteImage.requireSources(in: updated)
            try Format.checkBody(updated.body, hasSources: !updated.sources.isEmpty)
            updated.modified = Date()
            try snapshot.commit(updated, replacing: previous, adding: added, to: folder, imagePolicy: imagePolicy)
            return try snapshot.published(folder, at: library.root)
        }
    }

    /// Publish the single-document recovery copy before changing the original manifest.
    /// The caller owns the private location. A failed or repeated restore never consumes it.
    package static func remove(_ document: Document, from library: Library, backupAt backup: URL) throws -> Library {
        try logged(.remove) {
            try LibraryFiles.requireSeparateDestination(backup, outside: library.root)
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            guard snapshot.documents.contains(document),
                  let removed = snapshot.manifest.documents.first(where: { $0.id == document.id }) else {
                throw Format.changed
            }

            let recovery = try snapshot.manifest.subset([removed], libraryID: library.id)
            let paths = Set(removed.sources.map(\.path)).union([removed.path])
            let copy = snapshot.contents.filter { paths.contains($0.key) }
            guard copy.count == paths.count else { throw Format.invalid }
            let destination = try LibraryFiles(backup, writing: true, fresh: true)
            for (path, bytes) in copy { try destination.add(bytes.read(path), to: path) }
            try destination.verify(copy)
            let manifestBytes = try snapshot.recoveryBytes(for: recovery)
            try destination.publish(manifestBytes, replacing: nil)

            snapshot.manifest.documents.removeAll { $0.id == document.id }
            snapshot.manifest.prepareForWrite()
            snapshot.documents.removeAll { $0.id == document.id }
            snapshot.manifest.revision = UUID()
            let retained = Set(snapshot.manifest.documents.flatMap { $0.sources.map(\.path) })
            let encoded = try snapshot.manifest.encoded()
            try folder.verify(snapshot.contents)
            try destination.verify(copy)
            guard try destination.read(Policy.manifest, limit: Policy.maxManifest) == manifestBytes else {
                throw Format.changed
            }
            try folder.publish(encoded, replacing: snapshot.originalManifest)
            for (path, bytes) in copy where !retained.contains(path) {
                folder.retire(path, ifMatching: bytes)
            }
            return try snapshot.published(folder, at: library.root)
        }
    }

    package static func restore(from backup: URL, in library: Library) throws -> Library {
        try logged(.restore) {
            try LibraryFiles.requireSeparateDestination(backup, outside: library.root)
            let recovered = try Snapshot(LibraryFiles(backup))
            guard recovered.manifest.folderRecovery == nil else { throw Problem("请按文件夹恢复这份副本。") }
            guard recovered.manifest.id == library.id, recovered.documents.count == 1,
                  var document = recovered.documents.first else {
                throw Problem("该备份不属于这个知识库，或包含多篇文档。")
            }
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            guard !snapshot.documents.contains(where: { $0.id == document.id }) else {
                throw Problem("该文档已存在，未覆盖现有内容。")
            }
            guard snapshot.documents.count < Policy.maxTopics else {
                throw tooManyTopics
            }
            if let id = document.folderID, !snapshot.manifest.hierarchy.contains(where: { $0.id == id }) {
                document.folderID = nil
                document.position = nil
                Policy.logger.info("Restoring to root because the original folder is no longer available")
            } else if let rank = document.position {
                let occupied = snapshot.documents.compactMap { $0.folderID == document.folderID ? $0.position : nil }
                document.position = try Details.restoredRank(rank, occupied: occupied, in: Details.documentRanks)
            }
            let added = try snapshot.restoreSources(of: &document, from: recovered)
            try snapshot.commit(document, replacing: nil, adding: added, to: folder,
                                recoveryHeader: recovered.manifest.documents.first?.recoveryHeader)
            return try snapshot.published(folder, at: library.root)
        }
    }

    package static func export(_ library: Library, to root: URL) throws -> Library {
        try share(library, to: root, kind: .whole)
    }

    /// Produce a separate version-one library for older readers, without changing the working copy.
    package static func exportLegacy(_ library: Library, to root: URL) throws -> Library {
        try share(library, to: root, kind: .legacy)
    }

    /// A curated share is independently mountable even if every document was selected.
    package static func export(_ library: Library, to root: URL, including documentIDs: Set<UUID>) throws -> Library {
        try share(library, to: root, kind: .selection(documentIDs))
    }

    /// A folder share starts at the requested folder, even for a partial selection.
    package static func exportFolder(_ id: UUID, from library: Library, to root: URL,
                                     including selectedIDs: Set<UUID>? = nil) throws -> Library {
        try share(library, to: root, kind: .folder(id, selectedIDs))
    }

    /// Keep the same locked directory for manifest, referenced content and usage.
    /// The verified file table already contains the size of each unique original.
    static func readBackup(at root: URL, record: BackupRecord) throws -> (Library, LibraryUsage) {
        let folder = try LibraryFiles(publication: root)
        let snapshot = try Snapshot(folder, check: record.check)
        return (snapshot.library(at: root), try backupUsage(snapshot, in: folder))
    }

    private static func backupUsage(_ snapshot: Snapshot, in folder: LibraryFiles) throws -> LibraryUsage {
        let result = try usage(of: snapshot.manifest, bytes: snapshot.originalManifest, in: folder,
                               checked: snapshot.contents)
        try folder.verifyDirectories()
        return result
    }

    /// Bind creation to the exact saved manifest, even if an external editor
    /// replaces a file without changing its library ID or revision.
    package static func inspectBackupSource(_ library: Library) throws -> (usage: LibraryUsage, digest: String) {
        try logged(.inspectBackupSource) {
            try BackupDestination.validateDirectory(library.root)
            let folder = try LibraryFiles(publication: library.root)
            let snapshot = try Snapshot(folder, expecting: library)
            return (try backupUsage(snapshot, in: folder), Format.sha(snapshot.originalManifest))
        }
    }

    static func exportBackup(_ library: Library, to destination: URL, expectedDigest: String?) throws -> Library {
        try share(library, to: destination, kind: .backup(expectedDigest))
    }

    /// Restores use the same verified file pipeline as a whole-library export.
    /// Only the library identity and revision change, so both copies can be mounted.
    static func restoreBackup(_ library: Library, to destination: URL, record: BackupRecord) throws -> Library {
        try share(library, to: destination, kind: .restored(record))
    }

    private enum ExportKind { case whole, backup(String?), restored(BackupRecord), legacy, selection(Set<UUID>), folder(UUID, Set<UUID>?) }

    private static func share(_ library: Library, to root: URL, kind: ExportKind) throws -> Library {
        try logged(.export) {
            if case let .selection(selection) = kind {
                guard !selection.isEmpty, selection.count <= Policy.maxTopics,
                      selection.isSubset(of: Set(library.documents.map(\.id))) else {
                    throw Problem("请选择当前知识库中至少一篇有效文档。")
                }
            } else if case let .folder(id, selection) = kind {
                guard library.folders.contains(where: { $0.id == id }) else { throw Organization.missing }
                guard (selection?.count ?? 0) <= Policy.maxTopics else { throw tooManyTopics }
            }
            try LibraryFiles.requireSeparateDestination(root, outside: library.root)
            let source: LibraryFiles
            let snapshot: Snapshot
            switch kind {
            case .restored(let record):
                source = try LibraryFiles(publication: library.root)
                snapshot = try Snapshot(source, expecting: library, check: record.check)
            case .backup(let expected):
                source = try LibraryFiles(publication: library.root)
                snapshot = try Snapshot(source, expecting: library) { _, bytes in
                    if let expected, Format.sha(bytes) != expected { throw Format.changed }
                }
            default:
                source = try LibraryFiles(library.root)
                snapshot = try Snapshot(source, expecting: library)
            }
            var manifest: Format.Manifest
            let documents: [Document]
            let contents: [String: StoredFile]
            switch kind {
            case let .selection(selection):
                let selected = snapshot.manifest.documents.filter { selection.contains($0.id) }
                guard selected.count == selection.count else { throw Format.changed }
                manifest = try snapshot.manifest.subset(selected, libraryID: UUID())
                (documents, contents) = try snapshot.records(for: manifest)
            case let .folder(id, selection):
                manifest = try snapshot.folderShare(id, including: selection)
                (documents, contents) = try snapshot.records(for: manifest)
                Policy.logger.info("Exporting folder with \(manifest.hierarchy.count) folders and \(documents.count) documents")
            case .legacy:
                guard snapshot.supportsLegacy else { throw Problem(Policy.Legacy.incompatible) }
                let pages = snapshot.manifest.documents.map { page in
                    var flat = page
                    flat.folderID = nil
                    flat.tags = nil
                    flat.attributes = nil
                    flat.references = nil
                    flat.position = nil
                    return flat
                }
                manifest = Format.Manifest(id: UUID(), name: snapshot.manifest.name, revision: UUID(), documents: pages)
                try manifest.validate()
                documents = snapshot.documents.map { document in
                    var flat = document
                    flat.folderID = nil
                    flat.tags = []
                    flat.attributes = [:]
                    flat.references = [:]
                    flat.position = nil
                    return flat
                }
                contents = snapshot.contents
                Policy.logger.info("Exporting an independent version-one library")
            case .whole, .backup:
                manifest = snapshot.manifest
                documents = snapshot.documents
                contents = snapshot.contents
            case .restored:
                let original = snapshot.manifest
                manifest = Format.Manifest(schema: original.schema, id: UUID(), name: original.name,
                                           revision: UUID(), documents: original.documents, folders: original.folders,
                                           wikiSlots: original.wikiSlots)
                try manifest.validate()
                documents = snapshot.documents
                contents = snapshot.contents
            }
            let encoded: Data
            switch kind {
            case .backup:
                encoded = try snapshot.recoveryBytes(for: manifest)
            case .restored:
                encoded = try manifest.encoded()
            default:
                for i in manifest.documents.indices { manifest.documents[i].recoveryHeader = nil }
                encoded = try manifest.encoded()
            }
            if case .legacy = kind, encoded.count > Policy.Legacy.maxManifest {
                throw Problem(Policy.Legacy.incompatible)
            }
            let destination = try LibraryFiles(root, writing: true, fresh: true)
            // Never enumerate a source directory for export. Only validated, referenced files travel.
            for (path, bytes) in contents {
                try Task.checkCancellation()
                try destination.add(bytes.read(path), to: path)
            }
            try destination.verify(contents)
            switch kind {
            case .backup, .restored:
                try source.verifyDirectories()
                guard try source.read(Policy.manifest, limit: Policy.maxManifest) == snapshot.originalManifest
                else { throw Format.changed }
            default: break
            }
            try destination.publish(encoded, replacing: nil)
            return Library(id: manifest.id, name: manifest.name, revision: manifest.revision,
                           root: root, documents: documents, folders: manifest.hierarchy, hierarchical: manifest.hierarchical)
        }
    }

    package static func sourceURL(_ source: Source, in library: Library) throws -> URL {
        _ = try verifiedBytes(source, in: library, document: nil)
        return library.root.appending(path: Format.Original(source).path)
    }

    static func verifiedBytes(_ source: Source, in library: Library, document: UUID?) throws -> Data {
        try verifiedOriginal(source, in: library, document: document).bytes
    }

    static func verifiedOriginal(_ source: Source, in library: Library, document: UUID?) throws -> LibraryFormat.VerifiedOriginal {
        try logged(.sourceURL) {
            guard library.documents.contains(where: { $0.sources.contains(source) }) else { throw Format.invalid }
            let folder = try LibraryFiles(library.root)
            let (_, manifest) = try Snapshot.openManifest(folder, expecting: library)
            guard manifest.documents.contains(where: { page in
                guard document == nil || page.id == document else { return false }
                return page.sources.contains {
                $0.id == source.id && $0.name == source.name && $0.digest == source.digest
            } }) else { throw Format.invalid }
            let path = Format.Original(source).path
            let data = try folder.read(path, limit: Policy.maxBytes)
            return try Format.VerifiedOriginal(data, matching: source.digest)
        }
    }

    private static let tooManyFiles = Problem("每篇专题最多关联 \(Policy.maxFiles) 份资料。")
    private static let tooManyTopics = Problem("知识库最多存放 \(Policy.maxTopics) 个专题。")
    static let batchTooLarge = Problem("单次导入文件合计超过 \(Policy.maxBatchBytes / Policy.mebibyte) MiB，请分批导入。")

    private enum Operation: String {
        case create, upgradeLayout, load, loadImage, save, remove, restore, export, sourceURL, organize, importFiles
        case recoveryInfo, removeFolder, restoreFolder, replaceDocument, usage
        case planPublication, publish, inspectBackupSource
    }

    private static func logged<T>(_ operation: Operation, _ work: () throws -> T) throws -> T {
        let trace = UUID().uuidString
        let action = operation.rawValue
        Policy.logger.info("Store \(action, privacy: .public) start \(trace, privacy: .public)")
        do {
            let result = try work()
            Policy.logger.info("Store \(action, privacy: .public) complete \(trace, privacy: .public)")
            return result
        } catch {
            let code = (error as NSError).code
            Policy.logger.error("Store \(action, privacy: .public) failed \(trace, privacy: .public) \(code)")
            throw error
        }
    }

    /// Read-only planning and conversion use the same verified file set as a
    /// full backup. Never copy directory contents by enumerating arbitrary paths.
    static func migrationManifest(_ library: Library, folder: LibraryFiles) throws -> LibraryFormat.Manifest {
        var manifest = try Snapshot.openManifest(folder, expecting: library).1
        guard !library.markdownNative, !folder.interrupted, manifest.folderRecovery == nil,
              manifest.hierarchy.count <= MarkdownDisk.Rule.folders else { throw MarkdownPolicy.unsupported }
        manifest.schema = Policy.hierarchicalSchema
        manifest.folders = library.folders
        try manifest.arrangeWiki(in: folder)
        let layout = try WikiLayout(manifest)
        for path in layout.folders {
            let parts = path.components(separatedBy: MarkdownPolicy.separator)
            guard parts.count <= MarkdownDisk.Rule.depth,
                  let name = parts.last, !name.lowercased().hasSuffix(WikiLayout.assets),
                  !name.lowercased().hasSuffix(MarkdownDisk.Rule.placeholder) else { throw MarkdownPolicy.unsupported }
        }
        for doc in library.documents where !doc.references.isEmpty {
            let names = try WikiLinks.counts(in: doc.body)
            guard doc.references.keys.allSatisfy({ names[$0] != nil }) else { throw MigrationRule.references }
        }
        _ = try manifest.encoded()
        return manifest
    }

    static func stageMigration(_ backup: Library, at root: URL) throws {
        let source = try LibraryFiles(publication: backup.root)
        let snapshot = try Snapshot(source, expecting: backup)
        let manifest = try migrationManifest(backup, folder: source)
        let out = try LibraryFiles(root, writing: true, fresh: true)
        try out.createMarkdown(.init(id: backup.id, name: backup.name))
        let prior = try out.read(Policy.manifest, limit: Policy.maxManifest)
        for (path, file) in snapshot.contents {
            try Task.checkCancellation()
            try out.add(file.read(path), to: path)
        }
        try out.verify(snapshot.contents)
        try source.verifyDirectories()
        try out.publish(manifest.encoded(), replacing: prior)
        try out.preserveMigrationDates(manifest)
    }

    private struct Snapshot {
        let volume: MarkdownVolume?
        let originalManifest: Data
        var manifest: Format.Manifest
        var documents: [Document] = []
        var contents: [String: StoredFile] = [:]
        private var retired: [String: StoredFile] = [:]
        private var extracted: [String: [Segment]] = [:]
        private var storedBytes = 0
        private var parsedBytes = 0
        private var parsedSegments = 0
        private enum IndexOverflow: Error { case storedWord }
        private static let indexOrder: [AttachmentFormat.Origin] = [.verifiedOriginal, .legacyReindex, .compactReindex]
        private static let indexLimit = Problem("知识库可检索文本或段落数超出容量，请拆分知识库。")
        private var storedOrigin = AttachmentFormat.Origin.verifiedOriginal

        /// A selection can fit the full index even when its parent used the
        /// previous Word reader. Compare only freshly verified selected records.
        mutating func matchIndex(of prior: Library, ids: Set<UUID>) throws {
            guard manifest.id == prior.id, manifest.revision == prior.revision,
                  manifest.documents.contains(where: { $0.sources.contains { AttachmentFormat.kind(ext: $0.ext) == .word } })
            else { return }
            let expected = prior.documents.filter { ids.contains($0.id) }
            guard expected.count == documents.count, expected != documents else { return }
            for origin in Self.indexOrder.drop(while: { $0 != storedOrigin }).dropFirst() {
                var compatible = self
                try compatible.reindexStoredWords(as: origin)
                if compatible.documents == expected {
                    self = compatible
                    return
                }
            }
        }

        var supportsLegacy: Bool {
            !manifest.hasModernAttachments && !manifest.hasImageOnlyPDF && documents.count <= Policy.Legacy.maxTopics &&
                storedBytes <= Policy.Legacy.maxLibrary && parsedBytes <= Policy.Legacy.maxLibrary
        }

        init(_ folder: LibraryFiles, expecting existing: Library? = nil, authorization: MCPAccess.Grant? = nil,
             selection: Set<UUID>? = nil, expectedLibraryID: UUID? = nil,
             check: ((Format.Manifest, Data) throws -> Void)? = nil) throws {
            (originalManifest, manifest) = try Self.openManifest(folder, expecting: existing, expectedLibraryID: expectedLibraryID)
            volume = authorization == nil ? folder.markdown : nil
            if existing != nil, volume?.pending.isEmpty == false { throw MarkdownPolicy.unconfirmed }
            try check?(manifest, originalManifest)
            guard existing == nil || manifest.folderRecovery == nil else { throw Problem("文件夹恢复副本只能用于还原，不能直接改写或导出。") }
            if let authorization { try manifest.restrictForReading(authorization) }
            if let selection {
                manifest.documents.removeAll { !selection.contains($0.id) }
                guard manifest.documents.count == selection.count else { throw Format.changed }
            }
            // Rebuild only the authorized selection. No parse or integrity
            // error other than aggregate index overflow permits a retry.
            for origin in Self.indexOrder {
                storedOrigin = origin
                do {
                    try readDocuments(folder)
                    break
                } catch IndexOverflow.storedWord {
                    guard origin != Self.indexOrder.last else { throw Self.indexLimit }
                    Policy.logger.warning("Rechecking stored Word references against the original library budget")
                    documents.removeAll()
                    contents.removeAll()
                    extracted.removeAll()
                    storedBytes = .zero
                    parsedBytes = .zero
                    parsedSegments = .zero
                }
            }
            if let existing, existing.documents != documents { throw Format.changed }
        }

        private mutating func readDocuments(_ folder: LibraryFiles) throws {
            for page in manifest.documents {
                try Task.checkCancellation()
                let data = try folder.read(page.path, limit: Policy.maxRecord)
                let body = try page.body(in: data)
                try put(.init(checked: data, digest: page.digest, from: folder), at: page.path)
                var sources: [Source] = []
                for item in page.sources {
                    let source = try original(item, bytes: folder.read(item.path, limit: Policy.maxBytes), folder: folder)
                    try item.validateTextLayer(source.segments)
                    sources.append(source)
                }
                documents.append(Document(id: page.id, title: page.title, body: body, modified: page.modified,
                                          sources: sources, folderID: page.folderID, tags: page.tags ?? [],
                                          attributes: page.attributes ?? [:], references: page.references ?? [:], position: page.position))
            }
        }

        static func openManifest(_ folder: LibraryFiles, expecting existing: Library?,
                                 expectedLibraryID: UUID? = nil) throws -> (Data, Format.Manifest) {
            let bytes = try folder.manifestBytes(expectedLibraryID: expectedLibraryID ?? existing?.id)
            let manifest = try Format.Manifest.validated(bytes)
            if let expectedLibraryID, manifest.id != expectedLibraryID { throw Format.changed }
            try folder.configure(manifest)
            if let existing {
                guard existing.markdownNative == (folder.markdown != nil),
                      manifest.id == existing.id, manifest.revision == existing.revision,
                      manifest.name == existing.name, manifest.hierarchy == existing.folders else { throw Format.changed }
            }
            return (bytes, manifest)
        }

        func folderShare(_ id: UUID, including selection: Set<UUID>?) throws -> Format.Manifest {
            // Detach on a value copy only. The recovery metadata knows about the
            // old parent and sibling, so build the public manifest from scratch.
            var working = manifest
            let branch = try working.detachFolder(id)
            guard let root = branch.hierarchy.first(where: { $0.id == id }) else { throw Organization.missing }
            let available = Set(branch.documents.map(\.id))
            let selected = selection ?? available
            guard selected.isSubset(of: available), !selected.isEmpty || available.isEmpty else {
                throw Problem("只能选择此文件夹下的文档。有文档时至少选择一篇。")
            }
            let pages = branch.documents.filter { selected.contains($0.id) }
            var copy = Format.Manifest(id: UUID(), name: root.name, revision: UUID(), documents: pages)
            if selected == available {
                copy.folders = branch.hierarchy
            } else {
                copy.folders = try Organization.Tree(branch.hierarchy).ancestors(for: pages)
            }
            copy.prepareForWrite()
            try copy.validate()
            return copy
        }

        func records(for share: Format.Manifest) throws -> ([Document], [String: StoredFile]) {
            let ids = Set(share.documents.map(\.id))
            let selected = documents.filter { ids.contains($0.id) }
            let paths = Set(share.documents.flatMap { [$0.path] + $0.sources.map(\.path) })
            let bytes = contents.filter { paths.contains($0.key) }
            guard selected.count == ids.count, bytes.count == paths.count else { throw Format.invalid }
            if storedOrigin != .verifiedOriginal, selected.count < documents.count {
                // A separately mountable subset can fit the full index even if its parent cannot.
                var subset = self
                subset.manifest = share
                subset.documents = selected
                subset.contents = bytes
                for origin in Self.indexOrder.prefix(while: { $0 != storedOrigin }) {
                    var candidate = subset
                    do {
                        try candidate.reindexStoredWords(as: origin)
                        return (candidate.documents, bytes)
                    } catch IndexOverflow.storedWord { continue }
                }
                Policy.logger.info("Keeping the verified Word index for the exported selection")
            }
            return (selected, bytes)
        }

        private func indexFits(addingSegments count: Int, bytes: Int) -> Bool {
            count <= Format.maxLibrarySegments - parsedSegments && bytes <= Policy.maxIndexedText - parsedBytes
        }

        /// Both snapshots have already verified their files. Choose the index that
        /// reopening the merged library will use before generating Markdown excerpts.
        mutating func prepareRecovery(_ incoming: Snapshot, replacing id: UUID? = nil) throws {
            if storedOrigin == .verifiedOriginal, incoming.storedOrigin == .verifiedOriginal,
               indexFits(addingSegments: incoming.parsedSegments, bytes: incoming.parsedBytes) { return }
            // The removed references have already been debited. Compare both
            // sides under the same rules before regenerating any excerpts.
            var retained = self
            if let id { retained.documents.removeAll { $0.id == id } }
            for origin in Self.indexOrder {
                var target = retained
                var addition = incoming
                do {
                    if target.storedOrigin != origin { try target.reindexStoredWords(as: origin) }
                    if addition.storedOrigin != origin { try addition.reindexStoredWords(as: origin) }
                } catch IndexOverflow.storedWord { continue }
                guard target.indexFits(addingSegments: addition.parsedSegments, bytes: addition.parsedBytes)
                else { continue }
                Policy.logger.info("Verified the combined Word index before merging a recovery copy")
                self = target
                return
            }
            throw Self.indexLimit
        }

        // The regenerated Markdown excerpts must use the destination's verified index.
        mutating func restoreSources(of document: inout Document, from incoming: Snapshot,
                                     replacing id: UUID? = nil) throws -> Set<String> {
            try prepareRecovery(incoming, replacing: id)
            var added = Set<String>()
            for i in document.sources.indices {
                try Task.checkCancellation()
                let item = Format.Original(document.sources[i])
                guard let file = incoming.contents[item.path] else { throw Format.invalid }
                if contents[item.path] == nil { added.insert(item.path) }
                document.sources[i] = try original(item, bytes: file.read(item.path), backing: file)
            }
            return added
        }

        private mutating func reindexStoredWords(as origin: AttachmentFormat.Origin) throws {
            storedOrigin = origin
            extracted.removeAll()
            parsedSegments = .zero
            parsedBytes = .zero
            for i in documents.indices {
                try Task.checkCancellation()
                for j in documents[i].sources.indices {
                    let source = documents[i].sources[j]
                    let item = Format.Original(source)
                    let segments: [Segment]
                    if let cached = extracted[item.path] {
                        segments = cached
                    } else if AttachmentFormat.kind(ext: item.ext) == .word {
                        guard let file = contents[item.path], file.digest == item.digest else { throw Format.changed }
                        segments = try ExtractionCache.segments(file.read(item.path), item: item, origin: origin)
                    } else {
                        segments = source.segments
                    }
                    extracted[item.path] = segments
                    let refreshed = try indexedSource(item, segments: segments, storedRead: true)
                    documents[i].sources[j] = refreshed
                }
            }
        }

        mutating func commitOrganization(in previous: Library, to folder: LibraryFiles,
                                         imagePolicy: ImageMovePolicy = .move,
                                         beforeCommit: (Library) throws -> Void = { _ in }) throws -> Library {
            manifest.prepareForWrite()
            try manifest.validate()
            try manifest.arrangeWiki(in: folder, policy: imagePolicy)
            for (i, page) in manifest.documents.enumerated() {
                documents[i].folderID = page.folderID
                documents[i].tags = page.tags ?? []
                documents[i].attributes = page.attributes ?? [:]
                documents[i].references = page.references ?? [:]
                documents[i].position = page.position
            }
            guard manifest.hierarchical != previous.hierarchical || manifest.name != previous.name ||
                    manifest.hierarchy != previous.folders ||
                    documents != previous.documents else { return previous }
            manifest.revision = UUID()
            let encoded = try manifest.encoded()
            // Validate dependent edits against the actual proposed manifest,
            // including siblings renumbered by a move, before publishing it.
            let proposed = library(at: previous.root)
            try beforeCommit(proposed)
            try folder.verify(contents)
            try folder.publish(encoded, replacing: originalManifest)
            return try published(folder, at: previous.root)
        }

        func recoveryBytes(for subset: Format.Manifest) throws -> Data {
            guard let volume else { return try subset.encoded() }
            var archive = subset
            for i in archive.documents.indices {
                let page = archive.documents[i]
                guard let header = volume.headers[page.id], header.id == page.id else { throw Format.changed }
                let raw = try header.render(id: page.id, tags: header.tags, body: "")
                let standard = try MarkdownHeader("").render(id: page.id, tags: header.tags, body: "")
                if !raw.utf8.elementsEqual(standard.utf8) { archive.documents[i].recoveryHeader = raw }
            }
            return try archive.encoded()
        }

        mutating func commit(_ updated: Document, replacing previous: Format.Page?, adding added: Set<String>, to folder: LibraryFiles,
                             imagePolicy: ImageMovePolicy = .move, recoveryHeader: String? = nil) throws {
            let markdown = try Format.Page.markdown(updated)
            var page = Format.Page(updated, markdown: markdown)
            page.recoveryHeader = recoveryHeader ?? previous?.recoveryHeader
            manifest.revision = UUID()
            manifest.documents.removeAll { $0.id == updated.id }
            manifest.documents.insert(page, at: 0)
            documents.removeAll { $0.id == updated.id }
            documents.insert(updated, at: 0)
            let prior = previous.flatMap { remove(at: $0.path) }
            try put(.init(staging: markdown), at: page.path)
            manifest.prepareForWrite()
            try manifest.validate()
            try manifest.arrangeWiki(in: folder, policy: imagePolicy)
            let encoded = try manifest.encoded()
            try addBlobs(added, to: folder)
            try folder.add(markdown, to: page.path)
            try folder.verify(contents)
            if let previous, let prior { _ = try prior.checkedRead(previous.path, from: folder) }
            try folder.verify(retired)
            try folder.publish(encoded, replacing: originalManifest)
            if let previous, let prior { folder.retire(previous.path, ifMatching: prior) }
            for (path, blob) in retired where contents[path] == nil {
                folder.retire(path, ifMatching: blob)
            }
        }

        /// Release only this document's budget. Shared blobs stay reachable until
        /// the last document drops them. No on-disk data changes before publication.
        mutating func detachSources(from doc: Document, removing ids: Set<UUID>) {
            let retained = Set(manifest.documents.lazy.filter { $0.id != doc.id }.flatMap { $0.sources.map(\.path) })
            for source in doc.sources where ids.contains(source.id) {
                parsedSegments -= source.segments.count
                parsedBytes -= source.segments.reduce(0) { $0 + $1.text.utf8.count }
                let path = Format.Original(source).path
                if !retained.contains(path) {
                    retired[path] = remove(at: path)
                    extracted[path] = nil
                }
            }
        }

        func addBlobs(_ paths: Set<String>, to folder: LibraryFiles) throws {
            for path in paths.sorted() {
                try Task.checkCancellation()
                guard let data = contents[path] else { throw Format.invalid }
                try folder.addBlob(data.read(path), to: path)
            }
        }

        mutating func put(_ data: StoredFile, at path: String) throws {
            guard contents[path] == nil else { throw Format.invalid }
            storedBytes += data.count
            guard storedBytes <= Policy.maxLibrary else {
                throw Problem("原件和专题合计超过 \(Policy.maxLibrary) 字节，请拆分知识库。")
            }
            contents[path] = data
        }

        mutating func remove(at path: String) -> StoredFile? {
            let previous = contents.removeValue(forKey: path)
            storedBytes -= previous?.count ?? 0
            return previous
        }

        mutating func importSource(name: String, data: Data, digest: String, added: inout Set<String>) throws -> Source {
            let item = Format.Original(Source(name: name, digest: digest, segments: []))
            if contents[item.path] == nil { added.insert(item.path) }
            return try original(item, bytes: data)
        }

        mutating func original(_ item: Format.Original, bytes input: @autoclosure () throws -> Data,
                               folder: LibraryFiles? = nil, backing: StoredFile? = nil) throws -> Source {
            let segments: [Segment]
            if folder == nil, backing == nil, extracted[item.path] != nil,
               AttachmentFormat.kind(ext: item.ext) == .word {
                // A new reference must be validated and charged at its full
                // size, even if a stored reference is using the legacy index.
                let bytes = try input()
                guard Format.sha(bytes) == item.digest else { throw Format.changed }
                segments = try ExtractionCache.segments(bytes, item: item, origin: .newImport)
            } else if let cached = extracted[item.path] {
                segments = cached
            } else {
                let bytes = try input()
                guard Format.sha(bytes) == item.digest else { throw Format.changed }
                let file = backing ?? folder.map { StoredFile(checked: bytes, digest: item.digest, from: $0) }
                try put(file ?? .init(staging: bytes), at: item.path)
                segments = try ExtractionCache.segments(bytes, item: item, origin: file == nil ? .newImport : storedOrigin)
                extracted[item.path] = segments
            }
            return try indexedSource(item, segments: segments, storedRead: folder != nil)
        }

        private mutating func indexedSource(_ item: Format.Original, segments: [Segment], storedRead: Bool) throws -> Source {
            let bytes = segments.reduce(0) { $0 + $1.text.utf8.count }
            guard indexFits(addingSegments: segments.count, bytes: bytes) else {
                if storedRead,
                   manifest.documents.contains(where: { $0.sources.contains { AttachmentFormat.kind(ext: $0.ext) == .word } }) {
                    throw IndexOverflow.storedWord
                }
                throw Self.indexLimit
            }
            parsedSegments += segments.count
            parsedBytes += bytes
            return Source(id: item.id, name: item.name, digest: item.digest, segments: segments)
        }

        func published(_ folder: LibraryFiles, at root: URL) throws -> Library {
            if folder.committedMarkdown || storedOrigin != .verifiedOriginal {
                return try Snapshot(folder).library(at: root)
            }
            return library(at: root)
        }

        func library(at root: URL) -> Library {
            Library(id: manifest.id, name: manifest.name, revision: manifest.revision,
                    root: root, documents: documents, folders: manifest.hierarchy, hierarchical: manifest.hierarchical,
                    markdownNative: volume != nil, pendingIdentities: volume?.pending ?? [:],
                    missingReferences: volume?.missing ?? [])
        }
    }
}

private extension LibraryFormat.Manifest {
    /// This view never goes back to disk. Two selected roots may have the same name
    /// under different private parents. Keep both IDs and omit their parent paths.
    mutating func restrictForReading(_ grant: MCPAccess.Grant) throws {
        let visible: Set<UUID>
        switch try grant.scope(in: self) {
        case .wholeLibrary: return
        case .folders(let ids): visible = ids
        }
        folders = hierarchy.compactMap { folder in
            guard visible.contains(folder.id) else { return nil }
            let parent = folder.parentID.flatMap { visible.contains($0) ? $0 : nil }
            return LibraryFolder(id: folder.id, name: folder.name, parentID: parent)
        }
        documents.removeAll { $0.folderID.map(visible.contains) != true }
        let topics = Set(documents.map(\.id))
        for index in documents.indices {
            documents[index].references = documents[index].references?.filter { topics.contains($0.value) }
        }
    }
}

extension LibraryStore {
    /// Count referenced files once. Historical copies, trash, indexes and stray
    /// files outside the live manifest do not consume this library's byte budget.
    package static func usage(of library: Library) throws -> LibraryUsage {
        try logged(.usage) {
            let folder = try LibraryFiles(library.root)
            let (bytes, manifest) = try Snapshot.openManifest(folder, expecting: library)
            return try usage(of: manifest, bytes: bytes, in: folder)
        }
    }

    private static func usage(of manifest: Format.Manifest, bytes: Data, in folder: LibraryFiles,
                              checked: [String: StoredFile]? = nil) throws -> LibraryUsage {
        func count(_ path: String, limit: Int) throws -> Int {
            guard let checked else { return try folder.byteCount(path, limit: limit) }
            guard let file = checked[path] else { throw Format.changed }
            return file.count
        }
        var usage = LibraryUsage(schema: manifest.schema, manifestBytes: bytes.count)
        var files = [String: LibraryUsage.Original]()
        for page in manifest.documents {
            try Task.checkCancellation()
            usage.markdownBytes += try count(page.path, limit: Policy.maxRecord)
            for path in try folder.companions(page) {
                usage.wikiBytes += try folder.byteCount(path, limit: Policy.maxBytes)
                usage.wikiFileCount += 1
                guard usage.wikiBytes <= WikiLayout.maxBytes else { throw WikiLayout.tooLarge }
            }
            for source in page.sources {
                let path = source.path
                if files[path] == nil {
                    let count = try count(path, limit: Policy.maxBytes)
                    files[path] = .init(id: source.id, name: source.name, bytes: count, document: page.id)
                    usage.originalBytes += count
                }
                files[path]?.references += 1
            }
        }
        guard try folder.read(Policy.manifest, limit: Policy.maxManifest) == bytes else { throw Format.changed }
        usage.originals = files.values.sorted {
            $0.bytes == $1.bytes ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.bytes > $1.bytes
        }
        return usage
    }

    /// Restoring a snapshot is a fresh revision at the current location. Never
    /// accept loose file paths or an attachment list supplied by the history UI.
    package static func replaceDocument(_ id: UUID, in library: Library, from archive: Library) throws -> Library {
        try logged(.replaceDocument) {
            guard archive.id != library.id, archive.documents.count == 1, archive.documents.first?.id == id else {
                throw Problem("此历史版本不属于当前文档。")
            }
            try LibraryFiles.requireSeparateDestination(archive.root, outside: library.root)
            let source = try LibraryFiles(archive.root)
            let checked = try Snapshot(source, expecting: archive)
            guard var version = checked.documents.first else { throw Format.invalid }
            let folder = try LibraryFiles(library.root, writing: true)
            var current = try Snapshot(folder, expecting: library)
            guard let previous = current.manifest.documents.first(where: { $0.id == id }),
                  let doc = current.documents.first(where: { $0.id == id }) else { throw Format.changed }
            current.detachSources(from: doc, removing: Set(doc.sources.map(\.id)))
            let added = try current.restoreSources(of: &version, from: checked, replacing: id)
            version.folderID = doc.folderID
            version.position = doc.position
            version.modified = Date()
            try source.verify(checked.contents)
            guard try source.read(Policy.manifest, limit: Policy.maxManifest) == checked.originalManifest else {
                throw Format.changed
            }
            try current.commit(version, replacing: previous, adding: added, to: folder)
            return try current.published(folder, at: library.root)
        }
    }

    /// The list needs just the validated manifest. Full source integrity is
    /// checked under the backup lock before every restore.
    package static func recoveryInfo(at url: URL) throws -> RecoveryInfo {
        try logged(.recoveryInfo) {
            let (_, manifest) = try Snapshot.openManifest(LibraryFiles(url), expecting: nil)
            return try manifest.recoveryInfo()
        }
    }

    package static func removeFolder(_ folderID: UUID, from library: Library, backupAt backup: URL) throws -> Library {
        try logged(.removeFolder) {
            try LibraryFiles.requireSeparateDestination(backup, outside: library.root)
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            let removed = try snapshot.manifest.detachFolder(folderID)
            let documentIDs = Set(removed.documents.map(\.id))
            snapshot.documents.removeAll { documentIDs.contains($0.id) }
            let paths = Set(removed.documents.flatMap { [$0.path] + $0.sources.map(\.path) })
            let copy = snapshot.contents.filter { paths.contains($0.key) }
            guard paths.count == copy.count else { throw Format.invalid }
            let retained = Set(snapshot.manifest.documents.flatMap { $0.sources.map(\.path) })
            let encoded = try snapshot.manifest.encoded()
            let recovery = try snapshot.recoveryBytes(for: removed)
            let destination = try LibraryFiles(backup, writing: true, fresh: true)
            for (path, bytes) in copy {
                try Task.checkCancellation()
                try destination.add(bytes.read(path), to: path)
            }
            try folder.verify(snapshot.contents)
            try destination.withPreparedBackup(recovery, contents: copy) {
                try Task.checkCancellation()
                try folder.publish(encoded, replacing: snapshot.originalManifest)
            }
            for (path, bytes) in copy where !retained.contains(path) {
                folder.retire(path, ifMatching: bytes)
            }
            Policy.logger.info("Archived \(removed.hierarchy.count) folders, \(removed.documents.count) documents")
            return try snapshot.published(folder, at: library.root)
        }
    }

    package static func restoreFolder(from backup: URL, in library: Library, expectedID: UUID? = nil) throws -> Library {
        try logged(.restoreFolder) {
            try LibraryFiles.requireSeparateDestination(backup, outside: library.root)
            let source = try LibraryFiles(backup)
            let recovered = try Snapshot(source)
            if let expectedID, recovered.manifest.folderRecovery?.rootID != expectedID { throw Format.changed }
            let folder = try LibraryFiles(library.root, writing: true)
            var snapshot = try Snapshot(folder, expecting: library)
            try snapshot.manifest.restoreFolder(recovered.manifest)
            try snapshot.prepareRecovery(recovered)
            try snapshot.manifest.arrangeWiki(in: folder)
            let encoded = try snapshot.manifest.encoded()
            var added = Set<String>()
            for page in recovered.manifest.documents {
                try Task.checkCancellation()
                guard let markdown = recovered.contents[page.path] else { throw Format.invalid }
                try snapshot.put(markdown, at: page.path)
                for item in page.sources {
                    guard let bytes = recovered.contents[item.path] else { throw Format.invalid }
                    if snapshot.contents[item.path] == nil { added.insert(item.path) }
                    _ = try snapshot.original(item, bytes: bytes.read(item.path), backing: bytes)
                }
            }
            snapshot.documents.insert(contentsOf: recovered.documents, at: snapshot.documents.startIndex)
            try snapshot.addBlobs(added, to: folder)
            for page in recovered.manifest.documents {
                try Task.checkCancellation()
                guard let markdown = recovered.contents[page.path] else { throw Format.invalid }
                try folder.add(markdown.read(page.path), to: page.path)
            }
            try source.verify(recovered.contents)
            guard try source.read(Policy.manifest, limit: Policy.maxManifest) == recovered.originalManifest else {
                throw Format.changed
            }
            try folder.verify(snapshot.contents)
            try Task.checkCancellation()
            try folder.publish(encoded, replacing: snapshot.originalManifest)
            Policy.logger.info("Restored \(recovered.manifest.hierarchy.count) folders, \(recovered.documents.count) documents")
            return try snapshot.published(folder, at: library.root)
        }
    }
}

extension LibraryStore {
    /// nil revision is exclusively for a first publication into a chosen empty directory.
    package static func planPublication(_ source: Library, folderID: UUID?, to destination: URL,
                                        targetID: UUID, expectedRevision: UUID?,
                                        expectedDigest: String? = nil) throws -> PublicationPlan {
        try logged(.planPublication) {
            try Task.checkCancellation()
            guard targetID != source.id,
                  expectedDigest.map({ expectedRevision != nil && Format.validDigest($0) }) ?? true else {
                throw PublicationIssue.invalidTarget
            }
            if let folderID, !source.folders.contains(where: { $0.id == folderID }) { throw Organization.missing }
            try requireSeparatePublication(source.root, destination)
            let input = try LibraryFiles(publication: source.root)
            let output = try LibraryFiles(publication: destination, empty: expectedRevision == nil)
            let previous = try priorPublication(output, id: targetID, revision: expectedRevision, digest: expectedDigest)
            let snapshot = try Snapshot(input, expecting: source)
            let result = try projection(snapshot, folderID: folderID, to: destination, id: targetID, revision: UUID())
            try input.verifyDirectories()
            try output.verifyDirectories()
            let bytes = result.contents.values.reduce(result.manifest.count) { $0 + $1.count }
            Policy.logger.info("Publication preview \(result.library.documents.count) documents, \(bytes) bytes")
            return PublicationPlan(source: source, folderID: folderID, preview: result.library,
                                   previous: previous?.library(at: destination), bytes: bytes,
                                   manifestDigest: Format.sha(result.manifest),
                                   previousDigest: previous.map { Format.sha($0.originalManifest) },
                                   sourceDigest: Format.sha(snapshot.originalManifest),
                                   sourceDirectory: try input.identity(), targetDirectory: try output.identity())
        }
    }

    /// Lock only for the duration of the transaction. Rebuild the validated projection
    /// under lock before copying any records. The approved manifest must match exactly.
    package static func publish(_ plan: PublicationPlan) throws -> Library {
        try logged(.publish) {
            try Task.checkCancellation()
            let target = plan.preview
            try requireSeparatePublication(plan.source.root, target.root)
            let input = try LibraryFiles(publication: plan.source.root)
            guard try input.identity() == plan.sourceDirectory else { throw PublicationIssue.stale }
            let source = try Snapshot(input, expecting: plan.source) { _, data in
                guard Format.sha(data) == plan.sourceDigest else { throw PublicationIssue.stale }
            }
            let next = try projection(source, folderID: plan.folderID, to: target.root,
                                      id: target.id, revision: target.revision)
            guard Format.sha(next.manifest) == plan.manifestDigest else { throw PublicationIssue.stale }
            let output = try LibraryFiles(publication: target.root, empty: plan.previous == nil,
                                          updating: plan.targetDirectory)
            let previous = try priorPublication(output, id: target.id, revision: plan.previous?.revision,
                                                digest: plan.previousDigest)
            let old = previous?.contents ?? [:]
            var added = [String: StoredFile]()
            for (path, file) in next.contents {
                try Task.checkCancellation()
                if let item = old[path] {
                    guard item.digest == file.digest && item.count == file.count else { throw PublicationIssue.conflict }
                } else {
                    // Never claim an unrelated loose file at the same path, even with matching bytes.
                    try output.add(file.read(path), to: path)
                    added[path] = file
                }
            }
            try output.verify(old)
            try output.verify(added)
            try input.verify(source.contents)
            guard try input.read(Policy.manifest, limit: Policy.maxManifest) == source.originalManifest else {
                throw PublicationIssue.stale
            }
            try output.verifyDirectories()
            try Task.checkCancellation()
            try output.publish(next.manifest, replacing: previous?.originalManifest)
            let obsolete = old.filter { next.contents[$0.key] == nil }
            for (path, file) in obsolete { output.retire(path, ifMatching: file) }
            Policy.logger.info("Publication committed \(added.count) new files, \(obsolete.count) obsolete files")
            return next.library
        }
    }

    private static func requireSeparatePublication(_ source: URL, _ destination: URL) throws {
        do {
            try LibraryFiles.requireSeparateDestination(destination, outside: source)
            try LibraryFiles.requireSeparateDestination(source, outside: destination)
        } catch let issue as Problem { throw issue }
        catch { throw PublicationIssue.unavailable }
    }

    private static func priorPublication(_ folder: LibraryFiles, id: UUID, revision: UUID?,
                                         digest: String?) throws -> Snapshot? {
        guard let revision else { return nil }
        return try Snapshot(folder) { manifest, bytes in
            guard manifest.folderRecovery == nil, manifest.id == id, manifest.revision == revision,
                  digest.map({ Format.sha(bytes) == $0 }) ?? true else { throw PublicationIssue.conflict }
        }
    }

    private struct Projection {
        let library: Library
        let manifest: Data
        let contents: [String: StoredFile]
    }

    private static func projection(_ source: Snapshot, folderID: UUID?, to destination: URL,
                                   id: UUID, revision: UUID) throws -> Projection {
        let scope = try folderID.map { try source.folderShare($0, including: nil) } ?? source.manifest
        var result = Format.Manifest(schema: scope.schema, id: id, name: scope.name, revision: revision,
                                     documents: scope.documents, folders: scope.folders, wikiSlots: scope.wikiSlots)
        for i in result.documents.indices { result.documents[i].recoveryHeader = nil }
        var (documents, contents) = try source.records(for: scope)
        if folderID != nil {
            // Keep the author's Markdown intact, but do not publish IDs of private documents.
            let visible = Set(documents.map(\.id))
            for index in documents.indices where !documents[index].references.isEmpty {
                guard documents[index].id == result.documents[index].id else { throw Format.invalid }
                let links = documents[index].references.filter { visible.contains($0.value) }
                documents[index].references = links
                result.documents[index].references = links.isEmpty ? nil : links
            }
        }
        try result.validate()
        let library = Library(id: id, name: result.name, revision: revision, root: destination,
                              documents: documents, folders: result.hierarchy, hierarchical: result.hierarchical)
        return try Projection(library: library, manifest: result.encoded(), contents: contents)
    }
}

extension LibraryStore {
    /// Reuse the full reader, including source digests and all schema checks,
    /// with an already locked directory. No descriptor survives the preview.
    static func inspectOpening(_ folder: LibraryFiles, at root: URL,
                               check: @escaping (LibraryFormat.Manifest, Data) throws -> Void) throws -> Library {
        try logged(.load) {
            let snapshot = try Snapshot(folder, check: check)
            try folder.verifyDirectories()
            guard try folder.read(Policy.manifest, limit: Policy.maxManifest) == snapshot.originalManifest else {
                throw LibraryFormat.changed
            }
            return snapshot.library(at: root)
        }
    }
}
