import Foundation
import OSLog
import IsleCore

/// Read-only verification of the files referenced by one consistent manifest.
/// A file can have several consumers. Count its bytes once, but charge its
/// extracted text once per reference, in the same way as the loading path.
package struct LibraryAudit: Sendable {
    package struct Finding: Identifiable, Sendable {
        package enum Reason: String, Sendable {
            case unreadable = "无法安全读取"
            case mismatch = "与清单摘要不符"
            case markdown = "正文结构异常"
            case original = "原件无法解析"
        }
        package let id: String
        package let name: String
        package let documents: [String]
        package let reason: Reason
        package let detail: String
    }

    package struct Progress: Sendable {
        package let checked: Int
        package let total: Int
    }

    package let name: String
    package let schema: Int
    package let documents: Int
    package let originals: Int
    package let bytesRead: Int
    package let findings: [Finding]

    private enum Limits {
        static let progressSteps = 100
        static let mismatch = "文件字节已变化。请从同时备份的清单与内容副本中核对。"
    }

    private struct Reference {
        let item: LibraryFormat.Original
        var titles: [String] = []
    }

    private struct Checks {
        let folder: LibraryFiles
        let total: Int
        let progress: @Sendable (Progress) -> Void
        var checked = 0
        var bytes = 0
        var text = 0
        var segments = 0
        var verifiedCompatibilityBudget = false
        var findings = [Finding]()

        mutating func check(path: String, name: String, titles: [String], digest: String, limit: Int,
                            format: Finding.Reason, parse: (Data) throws -> [Segment]) throws {
            try Task.checkCancellation()
            defer {
                checked += 1
                if checked == total || checked.isMultiple(of: max(1, total / Limits.progressSteps)) {
                    progress(Progress(checked: checked, total: total))
                }
            }
            let data: Data
            do { data = try folder.read(path, limit: limit) }
            catch {
                findings.append(.init(id: path, name: name, documents: titles, reason: .unreadable,
                                      detail: error.localizedDescription))
                return
            }
            bytes += data.count
            guard bytes <= Policy.maxLibrary else { throw Problem("已读文件超过库容量上限，校验已停止。") }
            guard LibraryFormat.sha(data) == digest else {
                findings.append(.init(id: path, name: name, documents: titles, reason: .mismatch, detail: Limits.mismatch))
                return
            }
            let parts: [Segment]
            do { parts = try parse(data) }
            catch is CancellationError { throw CancellationError() }
            catch {
                findings.append(.init(id: path, name: name, documents: titles, reason: format,
                                      detail: error.localizedDescription))
                return
            }
            text += parts.reduce(0) { $0 + $1.text.utf8.count } * titles.count
            segments += parts.count * titles.count
        }
    }

    package static func inspect(at root: URL, expectedID: UUID? = nil, revision: UUID? = nil,
                                progress: @escaping @Sendable (Progress) -> Void = { _ in }) throws -> Self {
        let trace = UUID().uuidString
        Policy.logger.info("Audit started \(trace, privacy: .public)")
        do {
            try Task.checkCancellation()
            let folder = try LibraryFiles(root)
            let bytes = try folder.read(Policy.manifest, limit: Policy.maxManifest)
            let manifest = try LibraryFormat.Manifest.validated(bytes)
            try folder.configure(manifest)
            guard expectedID == nil || expectedID == manifest.id else { throw Problem("文件夹对应另一个知识库，已停止校验。") }
            guard revision == nil || revision == manifest.revision else { throw LibraryFormat.changed }
            var sources = [String: Reference]()
            for page in manifest.documents {
                try Task.checkCancellation()
                for item in page.sources {
                    sources[item.path, default: Reference(item: item)].titles.append(page.title)
                }
            }
            let total = manifest.documents.count + sources.count
            progress(.init(checked: 0, total: total))
            var checks = Checks(folder: folder, total: total, progress: progress)
            for page in manifest.documents {
                try checks.check(path: page.path, name: page.title, titles: [page.title], digest: page.digest,
                                 limit: Policy.maxRecord, format: .markdown) { data in
                    _ = try page.body(in: data)
                    return []
                }
            }
            for (path, ref) in sources.sorted(by: { $0.key < $1.key }) {
                try checks.check(path: path, name: ref.item.name, titles: ref.titles, digest: ref.item.digest,
                                 limit: Policy.maxBytes, format: .original) { data in
                    let segments = try LibraryFormat.segments(data, ext: ref.item.ext, origin: .verifiedOriginal)
                    try ref.item.validateTextLayer(segments)
                    return segments
                }
                if !checks.verifiedCompatibilityBudget,
                   checks.text > Policy.maxIndexedText || checks.segments > LibraryFormat.maxLibrarySegments {
                    guard sources.values.contains(where: { AttachmentFormat.kind(ext: $0.item.ext) == .word }) else {
                        throw Problem("可检索文字或段落超过上限，校验已停止。")
                    }
                    // Only the locked full reader can verify a legacy aggregate
                    // across shared references. It enforces the same limits.
                    _ = try LibraryStore.reopenConfirmed(folder, at: root)
                    checks.verifiedCompatibilityBudget = true
                }
            }
            try Task.checkCancellation()
            try folder.verifyDirectories()
            guard try folder.read(Policy.manifest, limit: Policy.maxManifest) == bytes else { throw LibraryFormat.changed }
            if let reason = folder.recoveryReason {
                checks.findings.append(.init(id: Policy.manifest, name: manifest.name, documents: [],
                                             reason: .mismatch, detail: reason))
            }
            Policy.logger.info("Audit finished \(trace, privacy: .public) checked \(total) issues \(checks.findings.count)")
            return Self(name: manifest.name, schema: manifest.schema, documents: manifest.documents.count,
                        originals: sources.count, bytesRead: checks.bytes, findings: checks.findings)
        } catch {
            let code = (error as NSError).code
            Policy.logger.error("Audit stopped \(trace, privacy: .public) code \(code)")
            throw error
        }
    }
}
