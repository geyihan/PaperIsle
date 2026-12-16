import Foundation

package struct LibraryUsage: Sendable {
    package struct Original: Identifiable, Sendable {
        package let id: UUID
        package let name: String
        package let bytes: Int
        package let document: UUID
        package internal(set) var references = 0
    }
    package let schema: Int
    package let manifestBytes: Int
    package internal(set) var markdownBytes = 0
    package internal(set) var originalBytes = 0
    package internal(set) var wikiBytes = 0
    var wikiFileCount = 0
    package internal(set) var originals: [Original] = []
    package var contentBytes: Int { markdownBytes + originalBytes }
}

package struct Library: Identifiable, Sendable {
    package let id: UUID
    package let name: String
    package let revision: UUID
    package let root: URL
    package let documents: [Document]
    package let folders: [LibraryFolder]
    package let hierarchical: Bool

    package init(id: UUID, name: String, revision: UUID, root: URL, documents: [Document], folders: [LibraryFolder] = [],
                 hierarchical: Bool = false) {
        self.hierarchical = hierarchical
        self.id = id
        self.name = name
        self.revision = revision
        self.root = root
        self.documents = documents
        self.folders = folders
    }
}

package struct Document: Codable, Identifiable, Sendable, Hashable {
    package let id: UUID
    package var title: String
    package var body: String
    package var modified: Date
    package var sources: [Source]
    package var folderID: UUID?
    package var tags: [String]
    package var attributes: [String: String]
    package var references: [String: UUID]
    package var position: Int?

    package init(id: UUID = UUID(), title: String, body: String, modified: Date = Date(), sources: [Source] = [],
                 folderID: UUID? = nil, tags: [String] = [], attributes: [String: String] = [:],
                 references: [String: UUID] = [:], position: Int? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.modified = modified
        self.sources = sources
        self.folderID = folderID
        self.tags = tags
        self.attributes = attributes
        self.references = references
        self.position = position
    }

    package func matches(_ query: String) -> Bool {
        let term = query.clean
        guard !term.isEmpty else { return true }
        return title.localizedCaseInsensitiveContains(term) ||
            tags.contains { $0.localizedCaseInsensitiveContains(term) } ||
            attributes.contains { $0.key.localizedCaseInsensitiveContains(term) || $0.value.localizedCaseInsensitiveContains(term) } ||
            body.localizedCaseInsensitiveContains(term) ||
            sources.contains { source in
                source.name.localizedCaseInsensitiveContains(term) ||
                    source.segments.contains { $0.text.localizedCaseInsensitiveContains(term) }
            }
    }
}

package struct LibraryFolder: Identifiable, Codable, Hashable, Sendable {
    package let id: UUID
    package var name: String
    package var parentID: UUID?
    package var profile: FolderProfile?

    package init(id: UUID = UUID(), name: String, parentID: UUID? = nil, profile: FolderProfile? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.profile = profile
    }
}

package enum LibraryChange: Sendable {
    case create(LibraryFolder)
    case rename(UUID, String)
    case moveFolder(UUID, UUID?)
    case removeEmpty(UUID)
    case moveDocuments(Set<UUID>, UUID?)
    case addTags(Set<UUID>, [String])
    case removeTags(Set<UUID>, [String])
    case renameTag(String, String)
    case deleteTag(String)
    case renameLibrary(String)
    case editFolder(UUID, FolderProfile)
    case orderFolders(UUID?, [UUID])
    case orderDocuments(UUID?, [UUID])
}

package struct ImportFile: Sendable {
    package let url: URL
    package let folders: [String]
    package let expectedDigest: String?

    package init(url: URL, folders: [String] = [], expectedDigest: String? = nil) {
        self.url = url
        self.folders = folders
        self.expectedDigest = expectedDigest
    }
}

package struct Source: Codable, Identifiable, Sendable, Hashable {
    package let id: UUID
    package let name: String
    package let digest: String
    package let segments: [Segment]

    package init(id: UUID = UUID(), name: String, digest: String, segments: [Segment]) {
        self.id = id
        self.name = name
        self.digest = digest
        self.segments = segments
    }
}

package struct Segment: Codable, Hashable, Sendable {
    package let locator: String
    package let text: String

    package init(locator: String, text: String) {
        self.locator = locator
        self.text = text
    }
}
