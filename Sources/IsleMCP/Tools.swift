import Foundation
import IsleCore
import OSLog

/// The process uses MCPAccess.Grant exclusively. A separate input lets tests simulate
/// replacement and revocation during a call without ever reading the user's registry.
protocol ToolGrant: Equatable {
    var id: UUID { get }
    func load() throws -> Library
    func verifyRevision(_ revision: UUID) throws
}

extension MCPAccess.Grant: ToolGrant {}

extension LibraryTool {
    func call(_ values: Object) throws -> Object {
        call(values, grants: MCPAccess.grants)
    }

    func call<Grant: ToolGrant>(_ values: Object, grants: () throws -> [Grant]) -> Object {
        let trace = UUID().uuidString
        let log = ProtocolConfig.logger
        log.info("MCP start \(self.rawValue, privacy: .public) \(trace, privacy: .public)")
        do {
            let args = try ToolArguments(values, tool: self)
            try Task.checkCancellation()
            let approved = try grants()
            let bytes = try execute(args, grants: approved)
            guard bytes.count <= Policy.maxReply else { throw ToolFailure.oversized }
            // A long search must not disclose a stale reply after revocation.
            try Task.checkCancellation()
            guard try approved == grants() else { throw ToolFailure.changed }
            log.info("MCP complete \(trace, privacy: .public) bytes=\(bytes.count, privacy: .public)")
            return Self.reply(String(decoding: bytes, as: UTF8.self), isError: false)
        } catch is CancellationError {
            log.info("MCP cancelled \(trace, privacy: .public)")
            return Self.reply(ToolFailure.cancelled.rawValue, isError: true)
        } catch {
            let failure: ToolFailure
            if case RPCError.params = error { failure = .params }
            else { failure = (error as? ToolFailure) ?? .unavailable }
            log.error("MCP failed \(trace, privacy: .public) \(failure.rawValue, privacy: .public)")
            return Self.reply(failure.rawValue, isError: true)
        }
    }

    private static func reply(_ text: String, isError: Bool) -> Object {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private func execute<Grant: ToolGrant>(_ args: ToolArguments, grants: [Grant]) throws -> Data {
        let requested = args.id(.library)
        let selected = grants.filter { requested == nil || $0.id == requested }
        guard requested == nil || selected.count == 1 else { throw ToolFailure.unavailable }
        if self == .topic || self == .source {
            guard let grant = selected.first else { throw ToolFailure.unavailable }
            let book = try grant.load()
            guard book.id == grant.id else {
                throw ToolFailure.unavailable
            }
            try Self.checkRevision(args, book)
            let bytes = try ToolBook(book).detail(args, tool: self)
            try Task.checkCancellation()
            try grant.verifyRevision(book.revision)
            return bytes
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
                    guard self == .topics || doc.matches(query) else { continue }
                    try page.append {
                        var row = try view.row(doc)
                        if self == .search { try ToolMatch.annotate(&row, doc: doc, query: query) }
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
        return bytes
    }

    private static func checkRevision(_ args: ToolArguments, _ book: Library) throws {
        if let expected = args.id(.revision), book.revision != expected { throw ToolFailure.revision }
    }
}
