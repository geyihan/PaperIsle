import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("会议行动项原文定位")
struct MeetingActionLocatorTests {
    private typealias Locator = MeetingActionLocator
    private enum Sample {
        static let title = "核对样稿 Alpha"
        static let pending = "- [ ] " + title
        static let completed = "  *\t[X]\t" + title.uppercased() + "  "
        static let single = MeetingNotePolicy.actions + "\n" + pending
        static let duplicate = single + "\n" + completed
        static let context = "说明 𠮷 e\u{301}"
    }

    @Test func checkedRowsRemainVisibleButExamplesAndOtherSectionsDoNotCount() throws {
        let lines = [MeetingNotePolicy.discussion, Sample.pending, MeetingNotePolicy.actions,
                     "~~~md", Sample.pending, "~~~", Sample.completed, "+ [x] 归档", "- [ ] ",
                     MeetingNotePolicy.materials, Sample.pending]
        let body = lines.joined(separator: "\r\n")
        let rows = try Locator.parse(body)
        #expect(rows.map(\.title) == [Sample.title.uppercased(), "归档"])
        #expect(rows.map(\.checked) == [true, true])
        #expect(rows.map(\.anchor.lineNumber) == [7, 8])
        #expect(rows.allSatisfy { !$0.anchor.duplicate })
        #expect(try MeetingActions.parse(body).isEmpty)
    }

    @Test func exactEditionPreservesSelectionOrderAndDistinctSameNameRows() throws {
        let rows = try Locator.parse(Sample.duplicate)
        try #require(rows.count == 2)
        #expect(rows.map(\.checked) == [false, true])
        #expect(rows.allSatisfy { $0.anchor.duplicate })
        #expect(rows[0].anchor.titleDigest == rows[1].anchor.titleDigest)
        let anchors = rows.reversed().map(\.anchor)
        #expect(try Locator.resolve(anchors, in: rows) == [.exact(rows[1]), .exact(rows[0])])
        #expect(try Locator.resolve([rows[0].anchor], in: rows) == [.exact(rows[0])])
    }

    @Test func duplicateOnEitherSideBlocksMatchingEvenWhenOnlyOneAnchorWasSaved() throws {
        let old = try #require(Locator.parse(Sample.duplicate).first).anchor
        let saved = try JSONDecoder().decode(MeetingActionAnchor.self, from: JSONEncoder().encode(old))
        let single = try Locator.parse(Sample.single)
        let duplicate = try Locator.parse(Sample.duplicate)
        let changed = try Locator.parse(Sample.duplicate + "\n")
        #expect(try Locator.resolve([saved], in: single) == [.ambiguous])
        #expect(try Locator.resolve(single.map(\.anchor), in: duplicate) == [.ambiguous])
        #expect(try Locator.resolve([saved], in: changed) == [.ambiguous])
    }

    @Test func conflictingClaimsNeverAssignOneRowTwice() throws {
        let rows = try Locator.parse(Sample.single)
        let current = try #require(rows.first)
        let older = try #require(Locator.parse(Sample.single + "\n").first).anchor
        let other = try #require(Locator.parse("\n" + Sample.single).first).anchor
        let conflicts: [Locator.Resolution] = [.ambiguous, .ambiguous]
        #expect(try Locator.resolve([current.anchor, current.anchor], in: rows) == conflicts)
        #expect(try Locator.resolve([older, other], in: rows) == conflicts)
        #expect(try Locator.resolve([older, current.anchor], in: rows) == [.ambiguous, .exact(current)])
        #expect(try Locator.resolve([current.anchor, older], in: rows) == [.exact(current), .ambiguous])
    }

    @Test func mixedEditionsAndRepeatedCurrentRowsAreRejectedBeforeMatching() throws {
        let current = try #require(Locator.parse(Sample.single).first)
        let shifted = try #require(Locator.parse("\n" + Sample.single).first)
        try #require(current.id != shifted.id)
        for rows in [[current, shifted], [current, current]] {
            #expect(throws: Problem.self) { try Locator.resolve([current.anchor], in: rows) }
        }
        let excess = Array(repeating: current.anchor, count: MeetingActionLedgerPolicy.maxEntries + 1)
        #expect(throws: Problem.self) { try Locator.resolve(excess, in: [current]) }
    }

    @Test func physicalNeighborsAffectContextButTogglingOnlyChangesEdition() throws {
        let prefix = [MeetingNotePolicy.actions, Sample.context, "- ["].joined(separator: "\r\n")
        let suffix = "] " + Sample.title + "\r\n下一行"
        let body = prefix + ChecklistSyntax.pending + suffix
        let original = try #require(Locator.parse(body).first)
        let expected = NSRange(location: prefix.utf16.count, length: ChecklistSyntax.pending.utf16.count)
        try #require(original.markerRange == expected)
        let toggled = (body as NSString).replacingCharacters(in: original.markerRange, with: ChecklistSyntax.complete)
        let checked = try #require(Locator.parse(toggled).first)
        #expect(!original.checked && checked.checked)
        #expect(original.anchor.contextDigest == checked.anchor.contextDigest)
        #expect(original.anchor.bodyDigest != checked.anchor.bodyDigest)
        #expect(try Locator.resolve([original.anchor], in: [checked]) == [.candidate(checked)])
        for edit in [body.replacingOccurrences(of: "说明", with: "示意"),
                     body.replacingOccurrences(of: "下一行", with: "下一段")] {
            let row = try #require(Locator.parse(edit).first)
            #expect(row.anchor.contextDigest != original.anchor.contextDigest)
        }
        let shifted = try #require(Locator.parse("前言\r\n" + body).first)
        #expect(shifted.anchor.contextDigest == original.anchor.contextDigest)
        #expect(shifted.anchor.bodyDigest != original.anchor.bodyDigest)
    }

    @Test func anyByteChangeRequiresConfirmationEvenIfTitleAndLineStillMatch() throws {
        let body = Sample.context + "\n" + Sample.single
        let original = try #require(Locator.parse(body).first).anchor
        let edits = [body.precomposedStringWithCanonicalMapping, body + "\n", Sample.single,
                     MeetingNotePolicy.actions + "\n" + Sample.completed]
        for edit in edits {
            let rows = try Locator.parse(edit)
            let candidate = try #require(rows.first)
            #expect(candidate.anchor.bodyDigest != original.bodyDigest)
            #expect(try Locator.resolve([original], in: rows) == [.candidate(candidate)])
        }
    }

    @Test func missingActionCannotBeReplacedByLineNumberOrNearbyText() throws {
        let anchor = try #require(Locator.parse(Sample.single).first).anchor
        for edit in [MeetingNotePolicy.actions + "\n- [ ] 新标题", MeetingNotePolicy.actions,
                     MeetingNotePolicy.discussion + "\n" + Sample.pending] {
            let rows = try Locator.parse(edit)
            #expect(try Locator.resolve([anchor], in: rows) == [.missing])
        }
    }

    @Test func persistedAnchorContainsOnlyDigestsAndPositionEvidence() throws {
        let body = Sample.context + "\r\n" + Sample.single
        let anchor = try #require(Locator.parse(body).first).anchor
        try anchor.validate()
        #expect(anchor.bodyDigest == LibraryFormat.sha(Data(body.utf8)))
        #expect(anchor.titleDigest == LibraryFormat.sha(Data(Organization.key(Sample.title).utf8)))
        let bytes = try JSONEncoder().encode(anchor)
        let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let text = fields.values.compactMap { $0 as? String }
        #expect(text.sorted() == [anchor.bodyDigest, anchor.titleDigest, anchor.contextDigest].sorted())
        #expect(fields.count == text.count + 2)
        #expect(try JSONDecoder().decode(MeetingActionAnchor.self, from: bytes) == anchor)
    }

    @Test func malformedEvidenceThrowsAndMismatchedEvidenceNeverFallsBackToTitle() throws {
        let rows = try Locator.parse(Sample.single)
        let original = try #require(rows.first).anchor
        func replacing(line: Int? = nil, body: String? = nil, title: String? = nil,
                       context: String? = nil) -> MeetingActionAnchor {
            MeetingActionAnchor(lineNumber: line ?? original.lineNumber, bodyDigest: body ?? original.bodyDigest,
                                titleDigest: title ?? original.titleDigest,
                                contextDigest: context ?? original.contextDigest, duplicate: original.duplicate)
        }
        let invalid = [replacing(line: .zero), replacing(line: PlanPolicy.maxMarkdownLine + 1),
                       replacing(body: ""), replacing(title: String(original.titleDigest.dropLast())),
                       replacing(context: String(repeating: "z", count: original.contextDigest.count))]
        for bad in invalid {
            #expect(throws: Problem.self) { try bad.validate() }
            #expect(throws: Problem.self) { try Locator.resolve([original, bad], in: rows) }
        }
        let unrelated = LibraryFormat.sha(Data(Sample.context.utf8))
        for mismatch in [replacing(line: original.lineNumber + 1), replacing(title: unrelated),
                         replacing(context: unrelated)] {
            #expect(try Locator.resolve([mismatch], in: rows) == [.missing])
        }
    }

    @Test func checkedDuplicatesCountTowardCapacityAndMalformedInputCannotYieldPartialRows() throws {
        let limit = MeetingActionPolicy.limit
        let rows = Array(repeating: Sample.completed, count: limit)
        let full = ([MeetingNotePolicy.actions] + rows).joined(separator: "\n")
        #expect(try Locator.parse(full).count == limit)
        #expect(throws: Problem.self) { try Locator.parse(full + "\n" + Sample.pending) }
        let long = String(repeating: "字", count: MeetingActionPolicy.titleLimit + 1)
        for title in [long, "含\t制表符", "异常\0"] {
            #expect(throws: Problem.self) { try Locator.parse(Sample.single + "\n- [x] " + title) }
        }
    }
}
