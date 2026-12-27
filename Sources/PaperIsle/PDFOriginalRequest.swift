import Foundation
import IsleCore
import IsleStorage
import OSLog

/// Snapshot for one user-requested original. Only use this on the loading
/// worker. The view must recheck its current mount and clipping on return.
struct PDFOriginalRequest: Sendable {
    let entry: Entry
    let item: Clipping

    func selection() throws -> PDFTextSelection {
        try Task.checkCancellation()
        try item.validate()
        guard item.key == entry.id, let anchor = item.pdfAnchor, let sourceID = item.sourceID,
              entry.library.root.isFileURL, CitationDocument(entry: entry).stable,
              entry.doc.sources.count <= Policy.maxFiles,
              let file = entry.doc.sources.first(where: { $0.id == sourceID }),
              file.attachmentKind == .pdf, file.digest == anchor.digest else { throw PDFTextAnchor.invalid }
        let page = ReadingPage(entry: entry, sourceID: sourceID)
        guard ClippingAnchor.locate(item, entry: entry, page: page) != nil else { throw PDFTextAnchor.invalid }
        try Task.checkCancellation()
        let result = try LibraryStore.pdfSelection(file, document: entry.doc.id, in: entry.library,
                                                  number: anchor.number, offset: anchor.offset, quote: item.quote)
        try Task.checkCancellation()
        Policy.logger.debug("Verified local PDF selection")
        return result
    }
}
