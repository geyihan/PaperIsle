import Darwin
import Foundation
import OSLog
import IsleCore

/// Per-user opt-in only. Neither an attached library nor a request supplies a grant.
package enum MCPAccess {
    package static let filename = "mcp-access.json"
    package static let maxLibraries = 32
    package static let maxFolderRoots = 256
    package static let defaultImagePreviews = false
    static let maxBytes = 256 * 1024

    enum Mode {
        static let directory = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        static let read = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        static let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let file = mode_t(S_IRUSR | S_IWUSR)
        static let permissions = mode_t(S_IRWXU | S_IRWXG | S_IRWXO | S_ISUID | S_ISGID | S_ISVTX)
        static let unsafeDirectory = mode_t(S_IWGRP | S_IWOTH)
        static let slash = "/", here = ".", parent = ".."
        static let aliases = ["/var/", "/tmp/", "/etc/"]
        static let systemRoot = "/private"
        static let staging = ".mcp-access-"
        static let invalid = Problem("本机 MCP 授权记录无效，已停止提供知识库内容。可在纸屿中撤回全部授权。")
        static let blocked = Problem("无法安全访问本机 MCP 授权目录或文件，请检查位置、权限与链接。")
        static let busy = Problem("本机 MCP 授权正在变更，请重试。")
        static let conflict = Problem("库标识或目录与现有授权冲突。请先撤回原授权。")
        static let selection = Problem("请选择 1 至 \(maxFolderRoots) 个不同的授权文件夹。")
        static let missing = Problem("授权文件夹已失效，已暂停此库的 MCP 访问。请重新选择范围或撤回授权。")
        static let path = Problem("MCP 授权路径无效。请选择绝对路径，不能使用磁盘根目录或符号链接。")
        static let full = Problem("MCP 授权数量或记录大小达到上限，最多可授权 \(maxLibraries) 个知识库。")
        static let failed = Problem("本机 MCP 授权未能保存，请检查目录权限和磁盘空间。")
        static let log = Logger(subsystem: Policy.subsystem, category: "mcp-access")
    }

    /// Lexical checks only. The UI can compare the loaded shelves even if a drive
    /// is offline. Every actual open still rejects symlinks in all components.
    package static func direct(_ url: URL) throws -> String {
        let path = url.path
        let decoded = url.path(percentEncoded: false)
        guard url.isFileURL, url.baseURL == nil, url.host?.isEmpty != false,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              path.hasPrefix(Mode.slash), path != Mode.slash, decoded == path || decoded == path + Mode.slash,
              !path.contains(Mode.slash + Mode.slash), !url.pathComponents.contains(Mode.here),
              !url.pathComponents.contains(Mode.parent),
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw Mode.path }
        let physical = Mode.aliases.contains(where: path.hasPrefix) ? Mode.systemRoot + path : path
        guard physical.utf8.count < Int(PATH_MAX) else { throw Mode.path }
        return physical
    }

    /// nil is reserved for whole-library access. A missing root suspends this library,
    /// even when the other roots are still present. Never follow a recycled folder name.
    package static func visibleFolders(_ roots: Set<UUID>?, in folders: [LibraryFolder]) throws -> Set<UUID>? {
        guard let roots else { return nil }
        guard !roots.isEmpty, roots.count <= maxFolderRoots else { throw Mode.selection }
        var children = [UUID?: [UUID]]()
        var known = Set<UUID>()
        for folder in folders {
            try Task.checkCancellation()
            guard known.insert(folder.id).inserted else { throw Mode.invalid }
            children[folder.parentID, default: []].append(folder.id)
        }
        guard roots.isSubset(of: known) else { throw Mode.missing }
        // Walk from the physical top in arbitrary manifest order, without recursion.
        var pending = (children[nil] ?? []).map { ($0, false) }
        var visible = Set<UUID>()
        while let (id, inherited) = pending.popLast() {
            try Task.checkCancellation()
            known.remove(id)
            let include = inherited || roots.contains(id)
            if include { visible.insert(id) }
            for child in children[id] ?? [] { pending.append((child, include)) }
        }
        guard known.isEmpty else { throw Mode.invalid }
        return visible
    }

    enum ReadScope {
        case wholeLibrary
        case folders(Set<UUID>)
    }

    private enum Coverage: String, Codable { case whole, folders }

    package struct Grant: Codable, Hashable, Sendable, Identifiable {
        package let id: UUID
        private let path: String
        package let folderIDs: Set<UUID>?
        package let imagePreviews: Bool
        /// Present only for a Markdown tree explicitly confirmed on this device.
        let directoryProof: String?
        package var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

        // A fixed CodingKeys enum would silently discard unknown keys, including misspelled scopes.
        private struct Field: CodingKey, Hashable {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
            static let id = Field(stringValue: "id"), path = Field(stringValue: "path")
            static let folderIDs = Field(stringValue: "folderIDs")
            static let imagePreviews = Field(stringValue: "imagePreviews")
            static let directoryProof = Field(stringValue: "directoryProof")
            static let scope = Field(stringValue: "scope")
            static let allowed: Set<Self> = [.id, .path, .folderIDs, .imagePreviews, .directoryProof, .scope]
        }

        fileprivate init(id: UUID, root: URL, folderIDs: Set<UUID>?, imagePreviews: Bool,
                         directoryProof: String?) throws {
            if let folderIDs, folderIDs.isEmpty || folderIDs.count > maxFolderRoots { throw Mode.selection }
            if let directoryProof, !LibraryFormat.validDigest(directoryProof) { throw Mode.invalid }
            self.id = id
            self.folderIDs = folderIDs
            self.imagePreviews = imagePreviews
            self.directoryProof = directoryProof
            _ = try direct(root)
            path = root.path
        }

        private static func identifier(_ raw: String) throws -> UUID {
            guard let id = UUID(uuidString: raw), id.uuidString == raw.uppercased() else { throw Mode.invalid }
            return id
        }

        package init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            guard Field.allowed.isSuperset(of: fields.allKeys) else { throw Mode.invalid }
            let id = try Self.identifier(fields.decode(String.self, forKey: .id))
            let path = try fields.decode(String.self, forKey: .path)
            guard path.hasPrefix(Mode.slash), path.utf8.count < Int(PATH_MAX) else { throw Mode.invalid }
            let root = URL(fileURLWithPath: path, isDirectory: true)
            guard root.path == path else { throw Mode.invalid }
            var roots: Set<UUID>?
            // An absent folder list must never silently upgrade a current folder grant.
            if let key = ClientPolicy.requireScope, decoder.userInfo[key] as? Bool == true || fields.contains(.scope) {
                let scope = try fields.decode(Coverage.self, forKey: .scope)
                guard (scope == .folders) == fields.contains(.folderIDs) else { throw Mode.invalid }
            }
            if fields.contains(.folderIDs) {
                let raw = try fields.decode([String].self, forKey: .folderIDs)
                guard !raw.isEmpty, raw.count <= maxFolderRoots else { throw Mode.invalid }
                let ids = try Set(raw.map(Self.identifier))
                guard ids.count == raw.count else { throw Mode.invalid }
                roots = ids
            }
            // An existing grant covers text only. Reject explicit null and non-Boolean values.
            let previews = fields.contains(.imagePreviews)
                ? try fields.decode(Bool.self, forKey: .imagePreviews) : defaultImagePreviews
            let proof = fields.contains(.directoryProof)
                ? try fields.decode(String.self, forKey: .directoryProof) : nil
            try self.init(id: id, root: root, folderIDs: roots, imagePreviews: previews, directoryProof: proof)
        }

        package func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: Field.self)
            try fields.encode(id, forKey: .id)
            try fields.encode(path, forKey: .path)
            try fields.encode(folderIDs == nil ? Coverage.whole : .folders, forKey: .scope)
            if let folderIDs {
                try fields.encode(folderIDs.map(\.uuidString).sorted(), forKey: .folderIDs)
            }
            if imagePreviews { try fields.encode(imagePreviews, forKey: .imagePreviews) }
            try fields.encodeIfPresent(directoryProof, forKey: .directoryProof)
        }

        package func matches(_ library: Library) -> Bool {
            guard id == library.id, library.markdownNative == (directoryProof != nil),
                  let candidate = try? direct(library.root) else { return false }
            return (try? direct(url)) == candidate
        }

        package func load() throws -> Library {
            try LibraryStore.loadAuthorized(self)
        }

        /// Failed identity checks never become a whole-library scope.
        func scope(in manifest: LibraryFormat.Manifest) throws -> ReadScope {
            guard manifest.id == id, manifest.folderRecovery == nil else { throw LibraryFormat.changed }
            guard let folderIDs else { return .wholeLibrary }
            guard let visible = try visibleFolders(folderIDs, in: manifest.hierarchy),
                  !visible.isEmpty else { throw Mode.missing }
            return .folders(visible)
        }

        package func verifyRevision(_ revision: UUID) throws {
            try LibraryStore.verifyAuthorized(self, revision: revision)
        }
    }

    /// Copies of one request share only the revisions that actually contributed
    /// to its result. Skipped libraries cannot suppress an unrelated response.
    fileprivate final class Delivery {
        private let lock = NSLock()
        private var snapshots = [Grant: UUID]()
        private var mixedRevisions = false
        private var plan: PlanSlot?
        private var notes = [UUID: UUID]()
        private var noteSlots: [UUID: PlanFile.Stamp]?

        func admittedNotes(in registry: Registry, client: Client) throws -> [UUID: PlanFile.Stamp] {
            if let pinned = lock.withLock({ noteSlots }) { return pinned }
            let slots = try registry.noteSlots(for: client)
            return lock.withLock {
                if let pinned = noteSlots { return pinned }
                noteSlots = slots
                return slots
            }
        }

        func pinNotes(_ grants: [UUID: UUID]) throws {
            try lock.withLock {
                for (library, grant) in grants {
                    if let previous = notes[library], previous != grant { throw ClientPolicy.stale }
                    notes[library] = grant
                }
            }
        }

        func validateNotes(in registry: Registry, client: Client) throws {
            let pinned = lock.withLock { notes }
            guard !pinned.isEmpty else { return }
            try registry.checkNotes(for: client, expected: pinned)
        }

        /// Check the admission slot while holding the directory lock. A queued
        /// request must never read a replacement snapshot, even if its reply
        /// would be discarded by the later delivery check.
        func pin(_ slot: PlanSlot?) throws {
            try lock.withLock {
                guard !mixedRevisions, plan == nil || plan == slot else {
                    mixedRevisions = true
                    PlanFile.log.notice("MCP plan changed since admission")
                    throw ClientPolicy.stale
                }
                self.plan = slot
            }
        }

        func validatePlan(in registry: Registry, client: Client) throws {
            let captured = try lock.withLock {
                guard !mixedRevisions else { throw LibraryFormat.changed }
                return plan
            }
            if let captured, try registry.planSlot(for: client) != captured {
                throw ClientPolicy.stale
            }
        }

        func record(_ grant: Grant, revision: UUID) {
            lock.withLock {
                if let prior = snapshots.updateValue(revision, forKey: grant), prior != revision {
                    mixedRevisions = true
                }
            }
        }

        func validate() throws {
            let captured = try lock.withLock {
                guard !mixedRevisions else { throw LibraryFormat.changed }
                return snapshots
            }
            for (grant, revision) in captured { try grant.verifyRevision(revision) }
        }
    }

    /// A request pins the registry file, never its directory lock. Even if a
    /// revoke/regrant writes identical JSON, the old inode cannot be reused.
    package struct Reader: AuthorizedLibraryReader {
        fileprivate let grant: Grant
        fileprivate let clientID: UUID
        fileprivate let generation: Registry.Stamp
        fileprivate let file: FileHandle
        fileprivate let delivery: Delivery

        package var id: UUID { grant.id }
        package var imagePreviews: Bool { grant.imagePreviews }
        var usesScopedMarkdownRevision: Bool { grant.directoryProof != nil && grant.folderIDs != nil }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.clientID == rhs.clientID && lhs.generation == rhs.generation && lhs.grant == rhs.grant
        }

        private func checkGeneration() throws {
            try Task.checkCancellation()
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, try Registry.Stamp(info) == generation else {
                throw Mode.busy
            }
        }

        private func withCurrentGrant<Value>(_ read: () throws -> Value) throws -> Value {
            try checkGeneration()
            let value = try read()
            try checkGeneration()
            return value
        }

        package func load() throws -> Library {
            let book = try withCurrentGrant { try grant.load() }
            delivery.record(grant, revision: book.revision)
            return book
        }

        package func loadImage(document: UUID, source: UUID, revision: UUID?) throws -> AuthorizedImage? {
            let image = try withCurrentGrant {
                try LibraryStore.loadAuthorizedImage(grant, document: document, source: source, revision: revision)
            }
            if let image { delivery.record(grant, revision: image.revision) }
            return image
        }

        package func verifyRevision(_ revision: UUID) throws {
            try withCurrentGrant { try grant.verifyRevision(revision) }
        }
    }

    package static func registry() throws -> Registry {
        try Registry(home: home(override: ProcessInfo.processInfo.environment[Policy.homeOverride]))
    }

    package static func home(override: String?) throws -> URL {
        guard let override else {
            return URL.applicationSupportDirectory.appending(path: Policy.app, directoryHint: .isDirectory)
        }
        guard override.hasPrefix(Mode.slash), override.utf8.count < Int(PATH_MAX),
              override.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw Mode.path }
        let home = URL(fileURLWithPath: override, isDirectory: true)
        _ = try direct(home)
        return home
    }

    /// Aggregate for advisory destination warnings only. Never supply this list to a tool.
    package static func grants() throws -> [Grant] { try registry().catalog().clients.flatMap(\.grants) }

    /// Admission captures a client revision before queuing any tool work.
    package struct Request {
        fileprivate let registry: Registry
        fileprivate let client: Client
        fileprivate let delivery = Delivery()
        package var clientID: UUID { client.id }

        package func audit(tool: String, outcome: MCPAudit.Outcome) throws {
            try MCPAudit.Store(home: registry.home).record(clientID: clientID, tool: tool, outcome: outcome)
        }

        /// Pin the queue admission generation without decoding task data on
        /// the control thread. Regranting cannot upgrade an enqueued request.
        package func pinPlan() throws {
            try delivery.pin(registry.admittedPlan(for: client))
        }

        package func submitProposal(_ proposal: PlanProposal) throws {
            try Task.checkCancellation()
            guard let (snapshot, slot) = try registry.readPlan(for: client, pin: delivery.pin)
            else { throw ClientPolicy.denied }
            try snapshot.grant.require(.proposals, client: client, generation: proposal.revision, project: proposal.project)
            let evidence = try ProposalEvidence(readers: proposal.sources == nil ? [] : readers(),
                                                sources: proposal.sources)
            try validateForDelivery()
            try registry.enqueue(proposal, client: client, slot: slot, grant: snapshot.grant) {
                // The audit uses a distinct subdirectory lock. A failure must
                // occur before publishing any new proposal or returning success.
                try audit(tool: MCPContract.PlanTool.propose.rawValue, outcome: .allowed)
                try evidence.verify()
            }
        }

        /// Only inspect file identities on the control thread. A queued
        /// discovery must not pick up a permission granted after admission.
        package func pinNoteTargets() throws -> Bool {
            try !delivery.admittedNotes(in: registry, client: client).isEmpty
        }

        package func noteTargets() throws -> [UUID: UUID] {
            let slots = try delivery.admittedNotes(in: registry, client: client)
            let grants = try registry.noteTargets(for: client, matching: slots)
            try delivery.pinNotes(grants)
            return grants
        }

        package func submitNote(_ proposal: NoteProposal) throws {
            try proposal.validate()
            let target = [proposal.library: proposal.grant]
            try registry.checkNotes(for: client, expected: target)
            try delivery.pinNotes(target)
            let evidence = try ProposalEvidence(readers: readers(), sources: proposal.sources,
                                                target: (proposal.library, proposal.revision))
            try validateForDelivery()
            try registry.enqueueNote(proposal, client: client) {
                try audit(tool: MCPContract.NoteTool.propose.rawValue, outcome: .allowed)
                try evidence.verify()
            }
        }

        package func plan() throws -> PlanSnapshot? {
            try registry.readPlan(for: client, pin: delivery.pin)?.0
        }

        package func readers() throws -> [Reader] {
            try registry.readers(for: client, delivery: delivery)
        }

        package func validate() throws {
            _ = try registry.catalog().index(of: client)
        }

        /// Never reopen a library for an already revoked client. Check again
        /// after disk I/O to catch revocation while validating the snapshots.
        package func validateForDelivery() throws {
            try validate()
            try delivery.validate()
            try delivery.validatePlan(in: registry, client: client)
            try delivery.validateNotes(in: registry, client: client)
            try validate()
        }
    }

    package static func revoke(id: UUID) throws { try registry().revoke(id: id) }
    // Migration must revoke in the same workspace that owns the draft archive.
    package static func revoke(id: UUID, home: URL) throws { try Registry(home: home).revoke(id: id) }
    package static func revokeAll() throws { try registry().revokeAll() }

    /// Never read the registry before taking the directory lock. Locking just
    /// the file would permit concurrent writers to lock different generations.
    package struct Registry: Sendable {
        let home: URL

        private enum Operation: String { case read, issue, allow, revoke, clear }
        fileprivate typealias Identity = LibraryFiles.Identity

        fileprivate struct Stamp: Equatable {
            let identity: Identity
            let bytes: off_t
            let seconds: Int
            let nanos: Int

            init(_ info: stat, clearing: Bool = false) throws {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      info.st_uid == geteuid() else { throw Mode.blocked }
                if !clearing {
                    guard info.st_mode & Mode.permissions == Mode.file, info.st_size > 0,
                          info.st_size <= maxBytes else { throw Mode.invalid }
                }
                identity = Identity(info)
                bytes = info.st_size
                seconds = info.st_ctimespec.tv_sec
                nanos = info.st_ctimespec.tv_nsec
            }
        }

        private struct Snapshot {
            let catalog: Catalog
            let stamp: Stamp
            let file: FileHandle
        }

        package func catalog() throws -> Catalog { try perform(.read)?.catalog ?? Catalog() }

        package func auditDenial(tool: String) throws {
            try MCPAudit.Store(home: home).record(clientID: nil, tool: tool, outcome: .denied)
        }

        package func authorize(_ key: Key?) throws -> Request {
            guard let key, let client = try catalog().clients.first(where: { $0.digest == key.digest })
            else { throw ClientPolicy.denied }
            return Request(registry: self, client: client)
        }

        func evidence(for client: Client, sources: [ProposalSource]?,
                      target: (library: UUID, revision: UUID)? = nil) throws -> ProposalEvidence {
            try ProposalEvidence(readers: readers(for: client, delivery: Delivery()), sources: sources, target: target)
        }

        fileprivate func readers(for client: Client, delivery: Delivery) throws -> [Reader] {
            guard let snapshot = try perform(.read) else { throw ClientPolicy.denied }
            _ = try snapshot.catalog.index(of: client)
            return client.grants.map {
                Reader(grant: $0, clientID: client.id, generation: snapshot.stamp, file: snapshot.file,
                       delivery: delivery)
            }
        }

        package func issue(name: String, replacing previous: Client? = nil) throws -> Issuance {
            guard ClientPolicy.validName(name), previous == nil || previous?.name == name else {
                throw ClientPolicy.name
            }
            let token = try Key.generate()
            guard let key = Key(token) else { throw ClientPolicy.random }
            let client = Client(id: previous?.id ?? UUID(), name: name, digest: key.digest,
                                revision: UUID(), grants: previous?.grants ?? [])
            try perform(.issue) { state in
                if let previous {
                    let index = try state.index(of: previous)
                    state.clients[index] = client
                } else {
                    guard state.clients.count < clientLimit else { throw ClientPolicy.full }
                    guard !state.clients.contains(where: { $0.name.lowercased() == name.lowercased() })
                    else { throw ClientPolicy.name }
                    state.clients.append(client)
                }
            }
            return Issuance(client: client, token: token)
        }

        package func remove(_ client: Client) throws {
            try perform(.revoke) { state in
                let index = try state.index(of: client)
                state.clients.remove(at: index)
            }
        }

        package func discardPending() throws {
            try perform(.revoke) { $0.pending.removeAll() }
        }

        package func allow(_ library: Library, for client: Client, folderIDs: Set<UUID>? = nil,
                           imagePreviews: Bool = defaultImagePreviews, replacing previous: Grant? = nil,
                           migrating pending: Grant? = nil) throws {
            if let pending {
                // Shared legacy entries have no confirmed Markdown tree. Reject
                // a mismatched migration before opening any document data.
                guard pending.directoryProof == nil, pending.matches(library), pending.folderIDs == folderIDs,
                      pending.imagePreviews == imagePreviews, previous == nil else { throw ClientPolicy.stale }
            }
            let entry = try checkedEntry(library, folderIDs, imagePreviews, previous)
            try perform(.allow) { state in
                if let pending {
                    guard entry.directoryProof == nil, let index = state.pending.firstIndex(of: pending)
                    else { throw ClientPolicy.stale }
                    state.pending.remove(at: index)
                }
                try state.update(client) { try replace(entry, previous: previous, in: &$0) }
            }
        }

        private func checkedEntry(_ library: Library, _ folderIDs: Set<UUID>?,
                                  _ previews: Bool, _ previous: Grant?) throws -> Grant {
            if let previous, !previous.matches(library) { throw Mode.conflict }
            if let folderIDs, folderIDs.isEmpty || folderIDs.count > maxFolderRoots { throw Mode.selection }
            _ = try direct(library.root)
            let proof = try LibraryStore.directoryProof(for: library)
            if let previous, previous.directoryProof != proof { throw MarkdownPolicy.staleGrant }
            let entry = try Grant(id: library.id, root: library.root, folderIDs: folderIDs,
                                  imagePreviews: previews, directoryProof: proof)
            // Validate the selected bytes before taking the short registry lock.
            _ = try LibraryStore.loadAuthorized(entry, preview: library)
            try Task.checkCancellation()
            return entry
        }

        private func replace(_ entry: Grant, previous: Grant?, in records: inout [Grant]) throws {
            let path = try direct(entry.url)
            if let index = records.firstIndex(where: { $0.id == entry.id && (try? direct($0.url)) == path }) {
                if previous == nil, records[index] == entry { return }
                guard records[index] == previous else { throw Mode.busy }
                records[index] = entry
                return
            }
            guard previous == nil else { throw Mode.busy }
            guard !records.contains(where: { $0.id == entry.id || (try? direct($0.url)) == path })
            else { throw Mode.conflict }
            guard records.count < maxLibraries else { throw Mode.full }
            records.append(entry)
        }

        package func revoke(id: UUID, for client: Client) throws {
            try perform(.revoke) { state in
                try state.update(client) { $0.removeAll { $0.id == id } }
            }
        }

        /// Unmount revokes every client's grant and any pending legacy entry in one transaction.
        func revoke(id: UUID) throws {
            try perform(.revoke) { state in
                state.pending.removeAll { $0.id == id }
                for client in state.clients where client.grants.contains(where: { $0.id == id }) {
                    try state.update(client) { $0.removeAll { $0.id == id } }
                }
            }
        }

        func revokeAll() throws { try perform(.clear) }

        /// The snapshot and the registry share one directory lock. Never nest
        /// catalog() here. Recheck the pinned catalog immediately before rename.
        func withPlanDirectory<Value>(client: Client, writing: Bool,
                                      _ work: (Int32, () throws -> Void) throws -> Value) throws -> Value {
            guard let fd = try directory() else { throw ClientPolicy.denied }
            defer { close(fd) }
            guard flock(fd, (writing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else { throw Mode.busy }
            defer { _ = flock(fd, LOCK_UN) }
            guard let current = try stamp(in: fd) else { throw ClientPolicy.denied }
            let snapshot = try read(current, in: fd)
            _ = try snapshot.catalog.index(of: client)
            func check() throws {
                try verify(fd)
                guard try stamp(in: fd) == current else { throw ClientPolicy.stale }
            }
            try check()
            return try withExtendedLifetime(snapshot.file) { try work(fd, check) }
        }

        /// Missing means no access. The server never initializes the desktop
        /// data directory, modifies permissions or creates a lock file.
        func directory() throws -> Int32? {
            let fd = open(try direct(home), Mode.directory)
            if fd < 0, errno == ENOENT { return nil }
            guard fd >= 0 else { throw Mode.blocked }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & Mode.unsafeDirectory == 0,
                  fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                close(fd)
                throw Mode.blocked
            }
            return fd
        }

        private func verify(_ fd: Int32) throws {
            guard let current = try directory() else { throw Mode.busy }
            defer { close(current) }
            guard try Identity.file(current) == Identity.file(fd) else { throw Mode.busy }
        }

        @discardableResult
        private func perform(_ operation: Operation, update: ((inout Catalog) throws -> Void)? = nil) throws -> Snapshot? {
            let trace = UUID().uuidString
            let label = operation.rawValue
            do {
                guard let fd = try directory() else {
                    guard operation != .allow && operation != .issue else { throw Mode.blocked }
                    return nil
                }
                defer { close(fd) }
                let mode = operation == .read ? LOCK_SH : LOCK_EX
                guard flock(fd, mode | LOCK_NB) == 0 else { throw Mode.busy }
                defer { _ = flock(fd, LOCK_UN) }
                let clear = operation == .clear
                let previous = try stamp(in: fd, clearing: clear)
                let snapshot = clear ? nil : try previous.map { try read($0, in: fd) }
                let records = snapshot?.catalog ?? Catalog()
                // Clearing a corrupt registry must remain possible. Only a
                // valid prior catalog can identify snapshots eligible for cleanup.
                let retired = clear ? previous.flatMap { try? read($0, in: fd).catalog.clients } : nil
                var next = records
                try update?(&next)
                try verify(fd)
                guard try stamp(in: fd, clearing: clear) == previous else { throw Mode.busy }
                guard operation != .read else { return snapshot }
                if next.isEmpty, previous != nil, clear || !records.isEmpty {
                    // Also works with a corrupt regular file or a full disk.
                    guard unlinkat(fd, filename, 0) == 0 else { throw Mode.failed }
                } else if next != records {
                    try publish(next, previous: previous, in: fd)
                }
                PlanFile.discardInvalidated(retired ?? records.clients, retaining: next.clients, in: fd)
                NoteFile.discardInvalidated(retired ?? records.clients, retaining: next.clients, in: fd)
                Mode.log.info("MCP grants \(label, privacy: .public) \(trace, privacy: .public) clients=\(next.clients.count)")
                return nil
            } catch {
                Mode.log.error("MCP grants \(label, privacy: .public) failed \(trace, privacy: .public)")
                throw error
            }
        }

        private func stamp(in fd: Int32, clearing: Bool = false) throws -> Stamp? {
            var info = stat()
            if fstatat(fd, filename, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw Mode.blocked }
                return nil
            }
            return try Stamp(info, clearing: clearing)
        }

        private func read(_ expected: Stamp, in fd: Int32) throws -> Snapshot {
            let file = openat(fd, filename, Mode.read)
            guard file >= 0 else { throw Mode.blocked }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            var info = stat()
            guard fstat(file, &info) == 0, try Stamp(info) == expected,
                  let data = try handle.read(upToCount: Int(expected.bytes) + 1), data.count == expected.bytes,
                  let catalog = try? Catalog.decode(data) else { throw Mode.invalid }
            return Snapshot(catalog: catalog, stamp: expected, file: handle)
        }

        private func publish(_ entries: Catalog, previous: Stamp?, in fd: Int32) throws {
            try entries.validate()
            let bytes = try JSONEncoder().encode(entries)
            guard bytes.count <= maxBytes else { throw Mode.full }
            let name = Mode.staging + UUID().uuidString
            let file = openat(fd, name, Mode.create, Mode.file)
            guard file >= 0 else { throw Mode.failed }
            defer { close(file) }
            let identity = try Identity.file(file)
            var committed = false
            defer {
                if !committed, identity.matches(fd, name: name) { _ = unlinkat(fd, name, 0) }
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try Task.checkCancellation()
            try verify(fd)
            var info = stat()
            let flags = previous == nil ? UInt32(RENAME_EXCL) : 0
            guard fstat(file, &info) == 0, try Stamp(info).bytes == bytes.count,
                  identity.matches(fd, name: name), try stamp(in: fd) == previous,
                  renameatx_np(fd, name, fd, filename, flags) == 0 else { throw Mode.failed }
            committed = true
        }
    }
}
