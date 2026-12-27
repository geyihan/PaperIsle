import Foundation
import IsleCore

enum ClippingPolicy {
    static let maxQuote = Policy.maxClippingCharacters
    static let maxNote = 1_000
    static let maxItems = 2_000
    static let maxOffset = ReadingPolicy.maxPosition
    static let maxFileBytes = 16 * 1024 * 1024
    static let maxLocator = 160
    static let maxLibraryName = 255
    static let fileName = "clippings.json"
    static let exportName = MarkdownExport.filename("纸屿摘录")
}

struct Clipping: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let key: EntryKey
    let sourceID: UUID?
    let documentTitle: String
    let libraryName: String
    let sourceName: String?
    let locator: String?
    let quote: String
    var note: String
    let offset: Int
    let created: Date
    let modified: Date
    // Absent in older local archives and for selections outside native PDF text.
    var pdfAnchor: PDFTextAnchor?
}
