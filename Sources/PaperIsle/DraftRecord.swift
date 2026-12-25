import CryptoKit
import Darwin
import Foundation
import IsleCore

/// Snapshot of typed fields only. The two fingerprints are comparisons, never
/// file locations or authorization to fetch, remove, or overwrite an original.
struct DraftRecord: Codable, Identifiable, Equatable, Sendable {
    enum Checkpoint { case current, externalConflict }
    let id: UUID
    let libraryID: UUID
    let libraryName: String
    let documentID: UUID
    let existing: Bool
    let folderID: UUID?
    let title: String
    let body: String
    let tags: String
    let attributes: [AttributeDraft]
    // Only pasted bytes, never the contents or absolute paths of external file selections.
    private(set) var pasted: [NoteImage]?
    let fileNames: [String]
    let removedNames: [String]
    let updated: Date

    private let location: Data
    private let originalDigest: Data?

    init(id: UUID, library: Library, original: Document, existing: Bool, folderID: UUID?,
         title: String, body: String, tags: String, attributes: [AttributeDraft],
         fileNames: [String], removedNames: [String], pasted: [NoteImage] = [], updated: Date = Date(),
         checkpoint: Checkpoint = .current) throws {
        self.id = id
        libraryID = library.id
        libraryName = library.name
        documentID = original.id
        self.existing = existing
        self.folderID = folderID
        self.title = title
        self.body = body
        self.tags = tags
        self.attributes = attributes
        self.pasted = pasted.isEmpty ? nil : pasted
        self.fileNames = fileNames
        self.removedNames = removedNames
        self.updated = updated
        guard let pathDigest = Self.pathDigest(library.root) else { throw DraftPolicy.changed }
        location = pathDigest
        originalDigest = existing ? LibraryBaseline.digest(original, path: nil) : nil
        try validate()
        // A conflict can be archived under its old fingerprint, never rebased
        // onto the new file. Both restore paths still require matches(_:).
        guard matches(library) || (checkpoint == .externalConflict && library.markdownNative)
        else { throw DraftPolicy.changed }
    }

    /// Preserve raw in-progress text, including empty fields, duplicate names,
    /// and incomplete separators. Saving a document still uses the strict parsers.
    private func validate() throws {
        func field(_ value: String, limit: Int) -> Bool {
            value.utf8.count <= limit * DraftPolicy.scalarBytes && value.count <= limit &&
                value.rangeOfCharacter(from: .controlCharacters) == nil
        }
        guard location.count == SHA256.byteCount,
              existing ? originalDigest?.count == SHA256.byteCount : originalDigest == nil,
              updated > .distantPast, updated < .distantFuture,
              field(libraryName, limit: Policy.maxName), !libraryName.clean.isEmpty, libraryName.clean == libraryName,
              field(title, limit: Policy.maxName),
              body.utf8.count <= Policy.maxRecord, body.count <= Policy.maxNote,
              body.rangeOfCharacter(from: DraftPolicy.forbiddenBody) == nil,
              tags.utf8.count <= LibraryTags.maxInputBytes, tags.rangeOfCharacter(from: .controlCharacters) == nil,
              attributes.count <= Policy.maxAttributes, Set(attributes.map(\.id)).count == attributes.count,
              attributes.allSatisfy({ field($0.name, limit: Policy.maxAttributeName) &&
                                      field($0.value, limit: Policy.maxAttributeValue) })
        else { throw DraftPolicy.invalid }
        if let pasted {
            guard pasted.count <= Policy.maxFiles, Set(pasted.map(\.digest)).count == pasted.count,
                  pasted.reduce(0, { $0 + $1.bytes.count }) <= DraftPolicy.maxBytes else { throw DraftPolicy.full }
            for image in pasted {
                guard NoteImage.used(image.path, in: body) else { throw DraftPolicy.badAttachment }
                try image.validate()
            }
        }
        guard fileNames.count <= Policy.maxFiles, removedNames.count <= Policy.maxFiles,
              existing || removedNames.isEmpty else { throw DraftPolicy.badAttachment }
        for name in fileNames + removedNames {
            guard field(name, limit: Policy.maxFileName), !name.clean.isEmpty, name.clean == name,
                  !name.hasPrefix(ImportScan.Limits.dot),
                  name.rangeOfCharacter(from: DraftPolicy.filenameSeparators) == nil,
                  Policy.extensions.contains((name as NSString).pathExtension.lowercased()) else {
                throw DraftPolicy.badAttachment
            }
        }
    }

    func preparingCopy(from library: Library?) throws -> Self {
        let source = library.flatMap { candidate in
            candidate.id == libraryID && Self.pathDigest(candidate.root) == location ? candidate : nil
        }
        let images = try ImagePaste.forCopy(body: body, pasted: pasted ?? [], document: documentID, in: source)
        var result = self
        result.pasted = images.isEmpty ? nil : images
        try result.validate()
        return result
    }

    static func pathDigest(_ url: URL) -> Data? {
        typealias Limits = ImportScan.Limits
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == Limits.allowedHost,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.path.hasPrefix(Limits.root), url.path != Limits.root, url.path.utf8.count < Int(PATH_MAX),
              url.path.rangeOfCharacter(from: .controlCharacters) == nil,
              !url.pathComponents.contains(Limits.dot), !url.pathComponents.contains(Limits.parent) else { return nil }
        return Data(SHA256.hash(data: Data(url.path.precomposedStringWithCanonicalMapping.utf8)))
    }

    /// Ignore unrelated library revisions, but never redirect a missing folder to the root.
    func matches(_ library: Library) -> Bool {
        guard library.id == libraryID, Self.pathDigest(library.root) == location else { return false }
        if let folderID, !library.folders.contains(where: { $0.id == folderID }) { return false }
        let current = library.documents.first { $0.id == documentID }
        if !existing { return current == nil }
        guard let current, LibraryBaseline.digest(current, path: nil) == originalDigest else { return false }
        var remaining = current.sources.map(\.name)
        for name in removedNames {
            guard let index = remaining.firstIndex(of: name) else { return false }
            remaining.remove(at: index)
        }
        return true
    }

    /// Both explicit recovery and automatic reopening validate the same
    /// original fingerprint, location, document identity and folder.
    func original(in library: Library) -> Document? {
        guard matches(library) else { return nil }
        if existing { return library.documents.first(where: { $0.id == documentID }) }
        return Document(id: documentID, title: "", body: "", folderID: folderID)
    }

    func canReplace(_ prior: Self) -> Bool {
        guard id == prior.id, documentID == prior.documentID, existing == prior.existing,
              updated > prior.updated || self == prior else { return false }
        // A new note can move between writable libraries while it is being drafted.
        return !existing || (libraryID == prior.libraryID && location == prior.location &&
                             originalDigest == prior.originalDigest)
    }

    /// Only the editor that adopted a successful save may advance this base.
    /// A newly committed note may have moved before its first save.
    func canFollowSave(of prior: Self) -> Bool {
        existing && id == prior.id && documentID == prior.documentID && updated > prior.updated &&
            (!prior.existing || (libraryID == prior.libraryID && location == prior.location))
    }

    private enum CodingKeys: CodingKey {
        case id, libraryID, libraryName, documentID, existing, folderID, title, body, tags
        case attributes, fileNames, removedNames, updated, location, originalDigest, pasted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func rows<T: Decodable>(_ type: T.Type, _ key: CodingKeys, limit: Int) throws -> [T] {
            var values = try container.nestedUnkeyedContainer(forKey: key)
            var result = [T]()
            while !values.isAtEnd {
                guard result.count < limit else { throw DraftPolicy.invalid }
                result.append(try values.decode(T.self))
            }
            return result
        }
        id = try container.decode(UUID.self, forKey: .id)
        libraryID = try container.decode(UUID.self, forKey: .libraryID)
        libraryName = try container.decode(String.self, forKey: .libraryName)
        documentID = try container.decode(UUID.self, forKey: .documentID)
        existing = try container.decode(Bool.self, forKey: .existing)
        folderID = try container.decodeIfPresent(UUID.self, forKey: .folderID)
        title = try container.decode(String.self, forKey: .title)
        body = try container.decode(String.self, forKey: .body)
        tags = try container.decode(String.self, forKey: .tags)
        attributes = try rows(AttributeDraft.self, .attributes, limit: Policy.maxAttributes)
        pasted = container.contains(.pasted) ? try rows(NoteImage.self, .pasted, limit: Policy.maxFiles) : nil
        fileNames = try rows(String.self, .fileNames, limit: Policy.maxFiles)
        removedNames = try rows(String.self, .removedNames, limit: Policy.maxFiles)
        updated = try container.decode(Date.self, forKey: .updated)
        location = try container.decode(Data.self, forKey: .location)
        originalDigest = try container.decodeIfPresent(Data.self, forKey: .originalDigest)
        try validate()
    }
}
