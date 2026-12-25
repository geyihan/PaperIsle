import Foundation
import IsleCore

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
