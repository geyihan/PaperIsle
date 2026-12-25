import Foundation
import OSLog
import IsleCore

/// A self-contained, read-only snapshot of one saved library. Private app state
/// never enters the archive. Paths within it are generated, not read from JSON.
package struct LibraryBackup: Sendable {
    package let root: URL
    package let library: Library
    package let usage: LibraryUsage
    package var created: Date { record.created }
    package var id: UUID { record.id }
    private let record: BackupRecord

    private enum Phase: String { case create, inspect, restore }
    private enum Limits {
        static let indexFiles = 2 // Library manifest and backup record.
        static let unverified = Problem("备份校验失败，文件可能缺失或已被修改。")
        static let changed = Problem("备份与预览不一致，请重新选择并校验备份。")
    }

    package static func destination(for usage: LibraryUsage, documents: Int, at url: URL,
                                    outside roots: [URL]) throws -> BackupDestination {
        guard (Policy.schema...Policy.hierarchicalSchema).contains(usage.schema),
              (0...Policy.maxTopics).contains(documents),
              (1...Policy.maxManifest).contains(usage.manifestBytes),
              (0...Policy.maxLibrary).contains(usage.markdownBytes),
              (0...Policy.maxLibrary).contains(usage.originalBytes),
              usage.contentBytes <= Policy.maxLibrary,
              (0...WikiLayout.maxBytes).contains(usage.wikiBytes),
              (0...WikiLayout.maxFiles).contains(usage.wikiFileCount),
              usage.originals.count <= documents * Policy.maxFiles else { throw LibraryFormat.invalid }
        // A valid compact manifest may grow when exported with the standard encoder.
        // The old flat staging names survive until the manifest is committed.
        let staged = usage.schema == Policy.hierarchicalSchema ? usage.markdownBytes : 0
        let bytes = usage.contentBytes + usage.wikiBytes + staged + Policy.maxManifest + BackupRecord.byteLimit
        return try BackupDestination(at: url, outside: roots, payloadBytes: bytes,
                                     fileCount: documents + usage.originals.count + Limits.indexFiles
                                     + usage.wikiFileCount + (staged > 0 ? documents : 0))
    }

    package static func create(_ library: Library, at url: URL, outside roots: [URL] = [],
                               expected: BackupDestination? = nil, sourceDigest: String? = nil) throws -> Self {
        try logged(.create) {
            if let sourceDigest, !LibraryFormat.validDigest(sourceDigest) { throw Limits.changed }
            try BackupDestination.validateDirectory(library.root)
            let usage = try LibraryStore.usage(of: library)
            let output = try destination(for: usage, documents: library.documents.count, at: url,
                                         outside: [library.root] + roots)
            try expected?.verifySameLocation(as: output)
            var result: Self?
            try output.publish { stage in
                let inner = BackupRecord.payload(in: stage)
                let copy = try LibraryStore.exportBackup(library, to: inner, expectedDigest: sourceDigest)
                let directory = try LibraryFiles(publication: inner)
                let manifest = try directory.read(Policy.manifest, limit: Policy.maxManifest)
                let record = BackupRecord(library: copy, manifest: manifest)
                try record.write(to: stage)
                let verified = try read(stage)
                guard verified.record == record, verified.library.documents == library.documents,
                      verified.library.folders == library.folders, verified.library.name == library.name
                else { throw Limits.unverified }
                // Build the return value before publication. No second, fallible I/O
                // step should make a successfully published directory look like a failure.
                result = Self(root: url, library: relocated(verified.library, to: BackupRecord.payload(in: url)),
                              usage: verified.usage, record: record)
            }
            guard let result else { throw Limits.unverified }
            return result
        }
    }

    package static func inspect(at url: URL) throws -> Self {
        try logged(.inspect) { try read(url) }
    }

    private static func read(_ root: URL) throws -> Self {
        try Task.checkCancellation()
        let envelope = try BackupRecord.read(from: root)
        let inner = BackupRecord.payload(in: root)
        let (library, usage) = try LibraryStore.readBackup(at: inner, record: envelope)
        guard try BackupRecord.read(from: root) == envelope else { throw Limits.changed }
        return Self(root: root, library: library, usage: usage, record: envelope)
    }

    package func restore(at url: URL, outside roots: [URL] = [],
                         expected: BackupDestination? = nil) throws -> Library {
        try Self.logged(.restore) {
            let output = try Self.destination(for: usage, documents: library.documents.count, at: url,
                                              outside: [root] + roots)
            try expected?.verifySameLocation(as: output)
            var result: Library?
            try output.publish { stage in
                guard try BackupRecord.read(from: root) == record else { throw Limits.changed }
                // The store reopens the locked snapshot and checks its manifest,
                // documents and originals against this exact preview before copying.
                let copy = try LibraryStore.restoreBackup(library, to: stage, record: record)
                let verified = try LibraryStore.load(at: stage)
                guard verified.id == copy.id, verified.revision == copy.revision,
                      verified.id != library.id, verified.revision != library.revision,
                      verified.name == library.name, verified.folders == library.folders,
                      verified.documents == library.documents,
                      try BackupRecord.read(from: root) == record else { throw Limits.changed }
                result = Self.relocated(verified, to: url)
            }
            guard let result else { throw Limits.unverified }
            return result
        }
    }

    private static func relocated(_ library: Library, to url: URL) -> Library {
        Library(id: library.id, name: library.name, revision: library.revision, root: url,
                documents: library.documents, folders: library.folders, hierarchical: library.hierarchical)
    }

    private static func logged<T>(_ phase: Phase, _ action: () throws -> T) throws -> T {
        let trace = UUID().uuidString
        Policy.logger.info("Backup \(phase.rawValue, privacy: .public) begin \(trace, privacy: .public)")
        do {
            try Task.checkCancellation()
            let result = try action()
            Policy.logger.info("Backup completed \(trace, privacy: .public)")
            return result
        } catch {
            Policy.logger.error("Backup failed \(trace, privacy: .public), code \((error as NSError).code)")
            throw error
        }
    }
}
