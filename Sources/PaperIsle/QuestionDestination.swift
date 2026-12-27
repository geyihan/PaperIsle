import Foundation
import IsleCore
import IsleStorage

enum QuestionDestination {
    /// Only the selected document may be read. Validate the catalogue
    /// intersection before touching disk and never launch the source URL.
    static func resolve(_ id: EvidencePassage.ID, answer: LibraryAnswer,
                        selection: SemanticSelection, checked: Set<EntryKey>?) throws -> ClippingTarget {
        try Task.checkCancellation()
        do {
            let (entry, quote) = try answer.current(id, selection: selection, checked: checked)
            let disk = try LibraryStore.loadSelection(at: entry.library.root, ids: [entry.doc.id])
            try Task.checkCancellation()
            guard let doc = disk.documents.first(where: { $0.id == entry.doc.id }),
                  CitationDocument(entry: entry).matches(Entry(library: disk, mode: entry.mode, doc: doc))
            else { throw QuestionPolicy.stale }
            // loadSelection already checked the original bytes and text layer.
            // CitationDocument also compares the segment strings byte for byte.
            try Task.checkCancellation()
            return ClippingTarget(question: quote, in: entry)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw QuestionPolicy.stale
        }
    }
}
