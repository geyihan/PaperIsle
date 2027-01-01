import Foundation
import IsleCore
import IsleStorage
import OSLog

/// Keep the text allowance independent of the optional binary content.
struct ToolPayload {
    private enum Key {
        static let content = "content", isError = "isError", type = "type"
        static let text = "text", image = "image", data = "data", mime = "mimeType"
    }

    let result: Object
    let byteCount: Int

    init(_ json: Data, image: ImagePreview? = nil) throws {
        guard json.count <= Policy.maxReply else { throw ToolFailure.oversized }
        var blocks = [Self.text(String(decoding: json, as: UTF8.self))]
        if let image {
            guard !image.bytes.isEmpty, image.bytes.count <= ImagePreview.maxBytes else { throw ToolFailure.oversized }
            blocks.append([Key.type: Key.image, Key.data: image.bytes.base64EncodedString(), Key.mime: image.mimeType])
        }
        result = [Key.content: blocks, Key.isError: false]
        byteCount = json.count + (image?.bytes.count ?? .zero)
    }

    private static func text(_ value: String) -> Object {
        [Key.type: Key.text, Key.text: value]
    }

    static func error(_ failure: ToolFailure) -> Object {
        [Key.content: [text(failure.rawValue)], Key.isError: true]
    }

    static func outputLimit(for response: Object) -> Int {
        guard let result = response["result"] as? Object,
              let blocks = result[Key.content] as? [Object],
              blocks.last?[Key.type] as? String == Key.image else { return ProtocolConfig.maxOutputBytes }
        return ProtocolConfig.maxImageOutputBytes
    }
}

extension LibraryTool {
    func serve(_ values: Object, access: MCPAccess.Request) -> Object {
        var result = call(values, grants: access.readers)
        // Empty grant sets have no readers to carry the registry generation.
        do { try access.validate() }
        catch { result = ToolPayload.error(.changed) }
        let failed = result["isError"] as? Bool != false
        let outcome: MCPAudit.Outcome = Task.isCancelled ? .cancelled : (failed ? .failed : .allowed)
        do {
            try access.audit(tool: rawValue, outcome: outcome)
        } catch {
            ProtocolConfig.logger.error("MCP audit unavailable")
            return ToolPayload.error(.audit)
        }
        // Output checks again after audit I/O and serialization.
        return result
    }

    func call<Grant: AuthorizedLibraryReader>(_ values: Object, grants: () throws -> [Grant]) -> Object {
        let trace = UUID().uuidString
        let log = ProtocolConfig.logger
        log.info("MCP start \(self.rawValue, privacy: .public) \(trace, privacy: .public)")
        do {
            let args = try ToolArguments(values, tool: self)
            try Task.checkCancellation()
            let approved = try grants()
            let payload = try execute(args, grants: approved)
            // Recheck after the last expensive step, including image conversion and base64.
            try Task.checkCancellation()
            guard try approved == grants() else { throw ToolFailure.changed }
            log.info("MCP complete \(trace, privacy: .public) bytes=\(payload.byteCount, privacy: .public)")
            return payload.result
        } catch is CancellationError {
            log.info("MCP cancelled \(trace, privacy: .public)")
            return ToolPayload.error(.cancelled)
        } catch {
            let failure: ToolFailure
            if case RPCError.params = error { failure = .params }
            else { failure = (error as? ToolFailure) ?? .unavailable }
            log.error("MCP failed \(trace, privacy: .public) \(failure.rawValue, privacy: .public)")
            return ToolPayload.error(failure)
        }
    }

    private func execute<Grant: AuthorizedLibraryReader>(_ args: ToolArguments, grants: [Grant]) throws -> ToolPayload {
        let requested = args.id(.library)
        let selected = grants.filter { requested == nil || $0.id == requested }
        guard requested == nil || selected.count == 1 else { throw ToolFailure.unavailable }
        if self == .image {
            guard let grant = selected.first, let document = args.id(.topic),
                  let source = args.id(.source) else { throw ToolFailure.unavailable }
            guard grant.imagePreviews else { throw ToolFailure.imageDisabled }
            guard let original = try grant.loadImage(document: document, source: source,
                                                    revision: args.id(.revision)) else { throw ToolFailure.revision }
            try Task.checkCancellation()
            let preview = try ImagePreview.make(original.bytes, name: original.name)
            let metadata = try ToolResult.imageDetails(preview, original: original, book: grant.id,
                                                       document: document, attachment: source)
            let payload = try ToolPayload(metadata, image: preview)
            try Task.checkCancellation()
            try grant.verifyRevision(original.revision)
            return payload
        }
        if self == .topic || self == .source {
            guard let grant = selected.first else { throw ToolFailure.unavailable }
            let book = try grant.load()
            guard book.id == grant.id else {
                throw ToolFailure.unavailable
            }
            try Self.checkRevision(args, book)
            let bytes = try ToolBook(book).detail(args, tool: self, imagePreviews: grant.imagePreviews)
            try Task.checkCancellation()
            try grant.verifyRevision(book.revision)
            return try ToolPayload(bytes)
        }

        let deadline = ContinuousClock.now + ToolLimits.searchDuration
        var snapshots = [(Grant, UUID)]()
        var page = ToolPage(args, tool: self)
        // Keep a single verified snapshot at a time. Unavailable grants have no public name or path.
        for grant in selected {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ToolFailure.timeout }
            try autoreleasepool {
                guard let book = try? grant.load(), book.id == grant.id else {
                    try Task.checkCancellation()
                    if requested != nil { throw ToolFailure.unavailable }
                    page.skipped += 1
                    return
                }
                try Self.checkRevision(args, book)
                snapshots.append((grant, book.revision))
                if requested != nil { page.revision = book.revision }
                if self == .libraries {
                    page.append { ToolResult.summary(book) }
                    return
                }
                let view = try ToolBook(book)
                if self == .folders {
                    try view.appendChildren(of: args.id(.parent), to: &page)
                    return
                }
                let included = try args.id(.folder).map(view.subtree)
                let query = args.query
                for doc in book.documents {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { throw ToolFailure.timeout }
                    if let included, doc.folderID.map(included.contains) != true { continue }
                    if let filter = args.filter, !filter.includes(doc) { continue }
                    guard query.isEmpty || doc.matches(query) else { continue }
                    try page.append {
                        var row = try view.row(doc)
                        if args.filter != nil {
                            let timestamp = MCPTime.lowerBound(doc.modified)
                            guard !timestamp.isEmpty else { throw ToolFailure.unavailable }
                            row[ToolResult.modified] = timestamp
                        }
                        if !query.isEmpty { try ToolMatch.annotate(&row, doc: doc, query: query) }
                        return row
                    }
                }
            }
        }
        guard ContinuousClock.now < deadline else { throw ToolFailure.timeout }
        let bytes = try page.encoded()
        // A document can move outside an approved folder without a registry
        // change. Recheck all contributors, including those counted off-page.
        for (grant, revision) in snapshots {
            try Task.checkCancellation()
            try autoreleasepool { try grant.verifyRevision(revision) }
            guard ContinuousClock.now < deadline else { throw ToolFailure.timeout }
        }
        return try ToolPayload(bytes)
    }

    private static func checkRevision(_ args: ToolArguments, _ book: Library) throws {
        if let expected = args.id(.revision), book.revision != expected { throw ToolFailure.revision }
    }
}
