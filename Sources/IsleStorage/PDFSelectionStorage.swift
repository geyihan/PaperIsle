import Foundation
import IsleCore

extension LibraryStore {
    /// Validate membership and the manifest under the same read lock used
    /// by original previews. Never open the URL of a PDF in an external app.
    package static func pdfSelection(_ file: Source, document: UUID, in library: Library,
                                     number: Int, offset: Int, quote: String) throws -> PDFTextSelection {
        try Task.checkCancellation()
        try LibraryFormat.validateOriginal(name: file.name, digest: file.digest)
        guard (file.name as NSString).pathExtension.lowercased() == Policy.pdfExtension, library.root.isFileURL,
              library.pendingIdentities[document] == nil, !library.missingReferences.contains(document),
              library.documents.contains(where: { $0.id == document && $0.sources.contains(file) }),
              (PDFPageLabel.first...Policy.maxPages).contains(number), offset >= 0, offset <= Policy.maxRecord,
              !quote.isEmpty, quote.utf8.count <= Policy.maxClippingCharacters * MemoryLayout<Unicode.Scalar>.size,
              quote.count <= Policy.maxClippingCharacters else { throw LibraryFormat.invalid }
        let original = try verifiedOriginal(file, in: library, document: document)
        return try PDFTextSelection(original: original, number: number, offset: offset, quote: quote)
    }
}
