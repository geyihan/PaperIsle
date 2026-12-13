import Foundation
import SQLite3
import Darwin
import CryptoKit
import OSLog
import IsleCore

/// This database is a disposable projection. Only the portable library can supply results.
actor LibraryDatabase {
    private let url: URL
    private var cached = [UUID: Snapshot]()
    private var lastFile: IndexFile.Stamp?

    init(url: URL) { self.url = url }

    func sync(_ shelves: [Shelf]) throws {
        _ = try indexed(shelves, term: nil)
    }

    /// Pass all mounted shelves, then intersect these exact matches with scope and filters.
    /// If the database is unavailable the caller can use the normal catalogue scan.
    func matching(_ query: String, in shelves: [Shelf]) throws -> Set<EntryKey> {
        let term = ReadingPolicy.query(query)
        if term.isEmpty && !query.clean.isEmpty { return [] }
        return try indexed(shelves, term: term)
    }

    private struct Snapshot {
        let shelf: Shelf
        let locale: String
        let digest: String

        func matches(_ item: Shelf, locale: String) -> Bool {
            let a = shelf.library, b = item.library
            // Array equality short-circuits when searches reuse the same immutable buffers.
            return self.locale == locale && a.revision == b.revision && a.name == b.name &&
                a.documents == b.documents && a.folders == b.folders
        }

        init(_ item: Shelf, locale: String) throws {
            shelf = item
            self.locale = locale
            let library = item.library
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var hash = SHA256()
            // Include extracted text even when a different reader produces it for the same PDF.
            hash.update(data: try encoder.encode([locale, library.name, library.revision.uuidString]))
            hash.update(data: try encoder.encode(library.folders))
            for doc in library.documents {
                try Task.checkCancellation()
                hash.update(data: try encoder.encode(doc))
            }
            digest = Data(hash.finalize()).base64EncodedString()
        }
    }

    private func indexed(_ shelves: [Shelf], term: String?) throws -> Set<EntryKey> {
        try Task.checkCancellation()
        var current = [UUID: Snapshot]()
        let locale = Locale.current
        for item in shelves {
            guard current[item.id] == nil, item.library.documents.count <= Policy.maxTopics,
                  Set(item.library.documents.map(\.id)).count == item.library.documents.count else {
                throw Problem("知识库标识重复或文档数量超出限制。")
            }
            if let prior = cached[item.id], prior.matches(item, locale: locale.identifier) {
                current[item.id] = prior
            } else {
                current[item.id] = try Snapshot(item, locale: locale.identifier)
            }
        }
        // Release references to unmounted libraries even when the cache is temporarily offline.
        let previous = cached
        cached = current
        let trace = UUID().uuidString
        let file: IndexFile
        do {
            file = try IndexFile(url, outside: shelves)
        } catch IndexFailure.locked(let code) {
            IndexSQL.log.info("Local index in use \(trace, privacy: .public), errno \(code)")
            throw IndexFailure.locked(code)
        }
        defer { file.releaseLock() }
        let before = try file.stamp()
        func run(_ path: String, fresh: Bool) throws -> Set<EntryKey> {
            let db = try IndexConnection(path)
            if fresh {
                try db.execute(IndexSQL.schema)
            } else if before != lastFile {
                try db.verify()
            }
            try db.execute(IndexSQL.begin)
            do {
                let stored = try db.signatures()
                let removed = stored.keys.filter { current[$0] == nil }
                let changed = current.values.filter { $0.digest != stored[$0.shelf.id] }
                for id in removed {
                    try Task.checkCancellation()
                    try db.erase(id)
                }
                for snapshot in changed {
                    try Task.checkCancellation()
                    let id = snapshot.shelf.id
                    // A cancelled sync may have changed the in-memory snapshot only. Patch
                    // from it exclusively when the committed signature and file still agree.
                    if !fresh, before == lastFile, let old = previous[id],
                       old.locale == snapshot.locale, old.digest == stored[id] {
                        try db.add(snapshot.shelf.library, digest: snapshot.digest, locale: locale, replacing: old.shelf.library)
                    } else {
                        if stored[id] != nil { try db.erase(id) }
                        try db.add(snapshot.shelf.library, digest: snapshot.digest, locale: locale)
                    }
                }
                let result = try term.map { try db.find($0, in: shelves, locale: locale) } ?? []
                try Task.checkCancellation()
                try db.execute(IndexSQL.commit)
                if !removed.isEmpty || !changed.isEmpty {
                    IndexSQL.log.info("Index committed \(trace, privacy: .public), replaced or removed \(removed.count), indexed \(changed.count)")
                }
                return result
            } catch {
                try? db.execute(IndexSQL.rollback)
                throw error
            }
        }
        do {
            let result: Set<EntryKey>
            do {
                guard before.bytes > 0 else { throw IndexFailure.rebuild }
                result = try run(file.path, fresh: false)
            } catch IndexFailure.rebuild {
                IndexSQL.log.info("Rebuilding local index \(trace, privacy: .public)")
                result = try file.rebuild { try run($0, fresh: true) }
            }
            lastFile = try file.stamp()
            return result
        } catch {
            lastFile = nil
            if !(error is CancellationError) {
                IndexSQL.log.error("Local index unavailable \(trace, privacy: .public), portable libraries unchanged")
            }
            throw error
        }
    }
}

private enum IndexFailure: Error {
    case rebuild, invalidPath, locked(Int32), openFailed(Int32), sqlite(Int32), binding, publication(Int32)
}

private enum IndexSQL {
    static let log = Logger(subsystem: Policy.subsystem, category: "local-index")
    static let version = 1
    static let identifier = 0x5049534C // PISL
    static let busyMilliseconds: Int32 = 250
    static let trigramLength = 3
    static let separator = "\n"
    static let quote = "\""
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    static let setup = """
        PRAGMA foreign_keys = ON;
        PRAGMA trusted_schema = OFF;
        PRAGMA temp_store = MEMORY;
        PRAGMA secure_delete = ON;
        """
    static let schema = """
        PRAGMA application_id = \(identifier);
        PRAGMA user_version = \(version);
        CREATE TABLE libraries(id TEXT PRIMARY KEY, name TEXT NOT NULL, revision TEXT NOT NULL, digest TEXT NOT NULL);
        CREATE TABLE folders(library TEXT REFERENCES libraries ON DELETE CASCADE, id TEXT NOT NULL, parent TEXT,
                             name TEXT NOT NULL, PRIMARY KEY(library,id));
        CREATE TABLE documents(rowid INTEGER PRIMARY KEY, library TEXT REFERENCES libraries ON DELETE CASCADE,
                               id TEXT NOT NULL, folder TEXT, title TEXT NOT NULL, body TEXT NOT NULL, UNIQUE(library,id));
        CREATE TABLE tags(document INTEGER REFERENCES documents ON DELETE CASCADE, name TEXT NOT NULL);
        CREATE INDEX tags_by_document ON tags(document);
        CREATE TABLE attributes(document INTEGER REFERENCES documents ON DELETE CASCADE, name TEXT NOT NULL,
                                value TEXT NOT NULL, PRIMARY KEY(document,name));
        CREATE TABLE sources(document INTEGER REFERENCES documents ON DELETE CASCADE, id TEXT NOT NULL,
                             name TEXT NOT NULL, digest TEXT NOT NULL, body TEXT NOT NULL, PRIMARY KEY(document,id));
        CREATE VIRTUAL TABLE lookup USING fts5(content, tokenize='trigram case_sensitive 1');
        """
    static let begin = "BEGIN IMMEDIATE"
    static let commit = "COMMIT"
    static let rollback = "ROLLBACK"
    static let library = "INSERT INTO libraries VALUES(?,?,?,?)"
    static let folder = "INSERT INTO folders VALUES(?,?,?,?)"
    static let document = "INSERT INTO documents(library,id,folder,title,body) VALUES(?,?,?,?,?)"
    static let tag = "INSERT INTO tags VALUES(?,?)"
    static let attribute = "INSERT INTO attributes VALUES(?,?,?)"
    static let source = "INSERT INTO sources VALUES(?,?,?,?,?)"
    static let index = "INSERT INTO lookup(rowid,content) VALUES(?,?)"
    static let stored = "SELECT id,digest FROM libraries"
    static let deleteTerms = "DELETE FROM lookup WHERE rowid IN (SELECT rowid FROM documents WHERE library=?)"
    static let deleteLibrary = "DELETE FROM libraries WHERE id=?"
    static let updateLibrary = "UPDATE libraries SET name=?,revision=?,digest=? WHERE id=?"
    static let deleteFolders = "DELETE FROM folders WHERE library=?"
    static let deleteDocumentTerms = "DELETE FROM lookup WHERE rowid IN (SELECT rowid FROM documents WHERE library=? AND id=?)"
    static let deleteDocument = "DELETE FROM documents WHERE library=? AND id=?"
    static let projection = "SELECT d.library,d.id FROM lookup JOIN documents d ON d.rowid=lookup.rowid WHERE "
    static let phrase = projection + "lookup MATCH ?"
    static let substring = projection + "instr(lookup.content, ?) > 0"
    static let verification = """
        SELECT (SELECT application_id FROM pragma_application_id) = \(identifier)
          AND (SELECT user_version FROM pragma_user_version) = \(version)
          AND (SELECT quick_check FROM pragma_quick_check) = 'ok'
          AND NOT EXISTS(SELECT 1 FROM pragma_foreign_key_check)
          AND NOT EXISTS(SELECT rowid FROM documents EXCEPT SELECT rowid FROM lookup)
          AND NOT EXISTS(SELECT rowid FROM lookup EXCEPT SELECT rowid FROM documents)
        """
    static let verifyTerms = "INSERT INTO lookup(lookup) VALUES('integrity-check')"

    // Fold both sides before literal lookup. Document.matches subsequently tests each
    // original field independently, preserving locale semantics and source boundaries.
    static func fold(_ value: String, locale: Locale) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
            .precomposedStringWithCanonicalMapping
    }
}

/// One synchronous operation owns this handle and its prepared statements. No pointer crosses an await.
private final class IndexConnection {
    private let handle: OpaquePointer
    private var statements = [String: OpaquePointer]()

    init(_ path: String) throws {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard status == SQLITE_OK, let db else {
            sqlite3_close_v2(db)
            throw IndexFailure.openFailed(status)
        }
        handle = db
        sqlite3_busy_timeout(db, IndexSQL.busyMilliseconds)
        try execute(IndexSQL.setup)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    private func check(_ status: Int32) throws {
        switch status {
        case SQLITE_OK: return
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_ERROR, SQLITE_SCHEMA: throw IndexFailure.rebuild
        default:
            IndexSQL.log.warning("SQLite operation failed, code \(status)")
            throw IndexFailure.sqlite(status)
        }
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    private func run(_ sql: String, _ args: [String?] = [], row: ((OpaquePointer) throws -> Void)? = nil) throws {
        if statements[sql] == nil {
            var result: OpaquePointer?
            try check(sqlite3_prepare_v2(handle, sql, -1, &result, nil))
            statements[sql] = result
        }
        guard let statement = statements[sql], sqlite3_bind_parameter_count(statement) == args.count else {
            throw IndexFailure.binding
        }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in args.enumerated() {
            let slot = Int32(offset + 1)
            if let value {
                guard !value.utf8.contains(0) else { throw IndexFailure.binding }
                try check(sqlite3_bind_text(statement, slot, value, -1, IndexSQL.transient))
            } else { try check(sqlite3_bind_null(statement, slot)) }
        }
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW, let row else { try check(status); return }
            try Task.checkCancellation()
            try row(statement)
        }
    }

    private func text(_ row: OpaquePointer, _ column: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(row, column),
              let value = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, column))),
                                 encoding: .utf8) else {
            throw IndexFailure.rebuild
        }
        return value
    }

    func verify() throws {
        var valid = false
        try run(IndexSQL.verification) { valid = sqlite3_column_int($0, 0) == 1 }
        guard valid else { throw IndexFailure.rebuild }
        try execute(IndexSQL.verifyTerms)
    }

    func signatures() throws -> [UUID: String] {
        var values = [UUID: String]()
        try run(IndexSQL.stored) { row in
            guard let id = UUID(uuidString: try self.text(row, 0)) else { throw IndexFailure.rebuild }
            values[id] = try self.text(row, 1)
        }
        return values
    }

    func erase(_ id: UUID) throws {
        try run(IndexSQL.deleteTerms, [id.uuidString])
        try run(IndexSQL.deleteLibrary, [id.uuidString])
    }

    func add(_ library: Library, digest: String, locale: Locale, replacing previous: Library? = nil) throws {
        let key = library.id.uuidString
        var skip = Set<UUID>()
        if let previous {
            let current = Dictionary(uniqueKeysWithValues: library.documents.map { ($0.id, $0) })
            for doc in previous.documents {
                try Task.checkCancellation()
                if current[doc.id] == doc {
                    skip.insert(doc.id)
                } else {
                    try run(IndexSQL.deleteDocumentTerms, [key, doc.id.uuidString])
                    try run(IndexSQL.deleteDocument, [key, doc.id.uuidString])
                }
            }
            try run(IndexSQL.updateLibrary, [library.name, library.revision.uuidString, digest, key])
            IndexSQL.log.info("Local index retained \(skip.count) unchanged documents")
        } else {
            try run(IndexSQL.library, [key, library.name, library.revision.uuidString, digest])
        }
        if previous?.folders != library.folders {
            if previous != nil { try run(IndexSQL.deleteFolders, [key]) }
            for folder in library.folders {
                try Task.checkCancellation()
                try run(IndexSQL.folder, [key, folder.id.uuidString, folder.parentID?.uuidString, folder.name])
            }
        }
        for doc in library.documents where !skip.contains(doc.id) {
            try Task.checkCancellation()
            try run(IndexSQL.document, [key, doc.id.uuidString, doc.folderID?.uuidString, doc.title, doc.body])
            let row = String(sqlite3_last_insert_rowid(handle))
            var fields = [doc.title, doc.body]
            for tag in doc.tags {
                try run(IndexSQL.tag, [row, tag])
                fields.append(tag)
            }
            for (name, value) in doc.attributes {
                try run(IndexSQL.attribute, [row, name, value])
                fields += [name, value]
            }
            for source in doc.sources {
                try Task.checkCancellation()
                let content = source.segments.map(\.text).joined(separator: IndexSQL.separator)
                try run(IndexSQL.source, [row, source.id.uuidString, source.name, source.digest, content])
                fields += [source.name, content]
            }
            let folded = IndexSQL.fold(fields.joined(separator: IndexSQL.separator), locale: locale)
            try run(IndexSQL.index, [row, folded])
        }
    }

    func find(_ query: String, in shelves: [Shelf], locale: Locale) throws -> Set<EntryKey> {
        let term = IndexSQL.fold(query, locale: locale)
        var candidates = Set<EntryKey>()
        if !term.isEmpty {
            let useFTS = term.unicodeScalars.count >= IndexSQL.trigramLength
            let quote = IndexSQL.quote
            let literal = quote + term.replacingOccurrences(of: quote, with: quote + quote) + quote
            try run(useFTS ? IndexSQL.phrase : IndexSQL.substring, [useFTS ? literal : term]) { row in
                guard let library = UUID(uuidString: try self.text(row, 0)),
                      let document = UUID(uuidString: try self.text(row, 1)) else { throw IndexFailure.rebuild }
                candidates.insert(.init(library: library, document: document))
            }
        }
        var exact = Set<EntryKey>()
        for shelf in shelves {
            for doc in shelf.library.documents {
                try Task.checkCancellation()
                let key = EntryKey(library: shelf.id, document: doc.id)
                if (term.isEmpty || candidates.contains(key)) && doc.matches(query) { exact.insert(key) }
            }
        }
        return exact
    }
}

/// The private index can be replaced after corruption. Never replace a linked file,
/// write into a mounted library or switch to a different inode during recovery.
private final class IndexFile {
    struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let bytes: off_t
        let seconds: Int
        let nanos: Int
    }

    private enum Settings {
        static let fileMode = mode_t(S_IRUSR | S_IWUSR)
        static let accessBits = mode_t(S_IRWXU | S_IRWXG | S_IRWXO)
        static let directory = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        static let create = O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK
        static let sidecars = ["-journal", "-wal", "-shm"]
        static let lockSuffix = ".lock"
        static let lockAttempts = 3
        static let retryDelay: useconds_t = 2_000
        static let aliases = ["/var/", "/tmp/", "/etc/"]
        static let prefix = "/private"
        static let temporary = ".paperisle-index-"
        static let server = "localhost"
        static let root = "/"
    }

    private let parent: Int32
    private var lockedFile: Int32 = -1
    private var ownsLock = false
    private let directory: URL
    private let name: String
    let path: String

    init(_ input: URL, outside shelves: [Shelf]) throws {
        let raw = input.path
        guard input.isFileURL, input.host == nil || input.host == "" || input.host == Settings.server,
              input.user == nil, input.password == nil, input.port == nil, input.query == nil, input.fragment == nil,
              !input.hasDirectoryPath, raw.hasPrefix(Settings.root), raw != Settings.root,
              raw.rangeOfCharacter(from: .controlCharacters) == nil, input.standardizedFileURL.path == raw,
              input.lastPathComponent != Policy.manifest else { throw IndexFailure.invalidPath }
        let canonical = Settings.aliases.contains(where: raw.hasPrefix) ? Settings.prefix + raw : raw
        let file = URL(fileURLWithPath: canonical, isDirectory: false)
        let container = file.deletingLastPathComponent()
        guard canonical.utf8.count < Int(PATH_MAX), !shelves.contains(where: {
            let root = $0.library.root.standardizedFileURL.resolvingSymlinksInPath().path
            return canonical == root || canonical.hasPrefix(root + Settings.root)
        }) else { throw IndexFailure.invalidPath }
        let fd = open(container.path, Settings.directory)
        guard fd >= 0 else { throw IndexFailure.invalidPath }
        parent = fd
        directory = container
        name = file.lastPathComponent
        path = canonical
        var marker = stat()
        guard fstatat(parent, Policy.manifest, &marker, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw IndexFailure.invalidPath
        }
        for suffix in Settings.sidecars {
            var info = stat()
            if fstatat(parent, name + suffix, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard Self.privateItem(info) else { throw IndexFailure.invalidPath }
            } else if errno != ENOENT { throw IndexFailure.invalidPath }
        }
        // The parent folder is also used by the clipping store. Do not hold its
        // directory lock while building the full-text index or processing queries.
        lockedFile = try prepare(name + Settings.lockSuffix, exclusive: false)
        try lock()
        close(try prepare(name, exclusive: false))
    }

    private func lock() throws {
        for attempt in 1...Settings.lockAttempts {
            try Task.checkCancellation()
            if flock(lockedFile, LOCK_EX | LOCK_NB) == 0 {
                ownsLock = true
                return
            }
            let code = errno
            guard (code == EWOULDBLOCK || code == EINTR), attempt < Settings.lockAttempts else {
                throw IndexFailure.locked(code)
            }
            usleep(Settings.retryDelay)
        }
    }

    func releaseLock() {
        // A concurrent process launch can briefly retain the descriptor through fork.
        // Release the lock at the end of this operation, independently of descriptor lifetime.
        guard ownsLock else { return }
        flock(lockedFile, LOCK_UN)
        ownsLock = false
    }

    deinit {
        releaseLock()
        if lockedFile >= 0 { close(lockedFile) }
        close(parent)
    }

    private static func privateItem(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_uid == geteuid()
    }

    private func prepare(_ file: String, exclusive: Bool) throws -> Int32 {
        let fd = openat(parent, file, Settings.create | (exclusive ? O_EXCL : 0), Settings.fileMode)
        guard fd >= 0 else { throw IndexFailure.invalidPath }
        var info = stat()
        guard fstat(fd, &info) == 0, Self.privateItem(info),
              info.st_mode & Settings.accessBits == Settings.fileMode || fchmod(fd, Settings.fileMode) == 0 else {
            close(fd)
            throw IndexFailure.invalidPath
        }
        return fd
    }

    func stamp() throws -> Stamp {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, Self.privateItem(info) else {
            throw IndexFailure.invalidPath
        }
        return Stamp(device: info.st_dev, inode: info.st_ino, bytes: info.st_size,
                     seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec)
    }

    func rebuild<T>(_ action: (String) throws -> T) throws -> T {
        let original = try stamp()
        let temp = Settings.temporary + UUID().uuidString
        close(try prepare(temp, exclusive: true))
        defer { unlinkat(parent, temp, 0) }
        let result = try action(directory.appending(path: temp).path)
        try Task.checkCancellation()
        guard try stamp() == original,
              Settings.sidecars.allSatisfy({ faccessat(parent, name + $0, F_OK, 0) != 0 && errno == ENOENT }),
              renameat(parent, temp, parent, name) == 0 else { throw IndexFailure.publication(errno) }
        return result
    }
}
