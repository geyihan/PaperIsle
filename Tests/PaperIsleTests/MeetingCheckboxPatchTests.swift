import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("会议行动项原文勾选与重开")
struct MeetingCheckboxPatchTests {
    private typealias Patch = MeetingCheckboxPatch
    private typealias Binding = MeetingActionBinding
    private typealias Ledger = MeetingActionLedger
    private typealias Locator = MeetingActionLocator

    private enum Sample {
        static let title = "复核样稿 𠮷 e\u{301} [ ]"
        static let pending = "  *\t[ ]\t" + title + "  "
        static let checked = "  *\t[x]\t" + title + "  "
        static let uppercase = "  *\t[X]\t" + title + "  "
        static let heading = MeetingNotePolicy.actions + "\r\n"
        static let single = heading + pending
        static let prior = heading + "- [ ] 整理旧样稿"
        static let prefix = MeetingNotePolicy.discussion + "\r" + pending + "\n" + heading
            + "~~~md\r\n" + pending + "\n~~~\r" + pending + "\n"
        static let suffix = "\r\n" + MeetingNotePolicy.materials + "\r" + pending
        static let pair = prefix + pending + suffix
        static let remote = "sample-task"
    }

    private func isolated(_ body: String = Sample.single, _ run: (Ledger, Binding) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let occurrence = try MeetingFixture.row(MeetingFixture.start).id
        let key = EntryKey(library: UUID(), document: UUID())
        let target = try #require(Locator.parse(body).last)
        let identity = UUID()
        let binding = Binding(occurrence: occurrence, key: key, anchor: target.anchor,
                              task: .local(id: identity), reviewIdentity: identity, state: .bound)
        try run(Ledger(home: home), binding)
    }

    @Test func onlySelectedDuplicateChangesAndPreviewKeepsOriginalWhitespace() throws {
        try isolated(Sample.pair) { empty, target in
            try #require(target.anchor.duplicate)
            let ledger = try empty.insert(target)
            let patch = try Patch(body: Sample.pair, binding: target, ledger: ledger, desiredChecked: true)
            let expected = Sample.prefix + Sample.checked + Sample.suffix
            #expect(patch.body.utf8.elementsEqual(expected.utf8))
            #expect(patch.before.utf8.elementsEqual(Sample.pending.utf8))
            #expect(patch.after.utf8.elementsEqual(Sample.checked.utf8))
            #expect(ChecklistParser.isSingleToggle(from: Sample.pair, to: patch.body))
            try ledger.check()
        }
    }

    @Test func reopenUppercaseMarkerAtEndOfFileWithoutAddingANewline() throws {
        let body = Sample.heading + Sample.uppercase
        try isolated(body) { empty, seed in
            var target = seed
            target.task = .remote(linkID: UUID(), remoteID: Sample.remote)
            var receipt = target
            receipt.reviewIdentity = nil
            let pending = try empty.insert(receipt)
            #expect(throws: Problem.self) {
                try Patch(body: body, binding: receipt, ledger: pending, desiredChecked: false)
            }
            let ledger = try pending.update(target, replacing: receipt)
            let patch = try Patch(body: body, binding: target, ledger: ledger, desiredChecked: false)
            #expect(patch.body.utf8.elementsEqual(Sample.single.utf8))
            #expect(patch.before.utf8.elementsEqual(Sample.uppercase.utf8))
            #expect(patch.after.utf8.elementsEqual(Sample.pending.utf8))
            #expect(throws: Problem.self) {
                try Patch(body: body, binding: target, ledger: ledger, desiredChecked: true)
            }
            try ledger.check()
        }
    }

    @Test func refreshIncludesReservedNeighborButExcludesOtherEditionsAndDocuments() throws {
        try isolated(Sample.pair) { empty, target in
            let first = try #require(Locator.parse(Sample.pair).first)
            let neighbor = Binding(occurrence: target.occurrence, key: target.key, anchor: first.anchor,
                                   task: .remote(linkID: UUID(), remoteID: nil))
            let prior = Binding(occurrence: target.occurrence, key: target.key,
                                anchor: try #require(Locator.parse(Sample.prior).first).anchor, task: .local(id: UUID()))
            let other = try MeetingFixture.row(calendar: UUID().uuidString)
            let outside = Binding(occurrence: other.id, key: EntryKey(library: UUID(), document: target.key.document),
                                  anchor: target.anchor, task: .local(id: UUID()))
            let ledger = try empty.insert(target).insert(prior).insert(outside).insert(neighbor)
            let patch = try Patch(body: Sample.pair, binding: target, ledger: ledger, desiredChecked: true)
            let rows = try Locator.parse(patch.body)
            let adjacent = try #require(rows.first).anchor
            let selected = try #require(rows.last).anchor
            #expect(adjacent.contextDigest != first.anchor.contextDigest)
            #expect(patch.anchors == [neighbor.id: adjacent, target.id: selected])
            try ledger.check()
            _ = try ledger.refreshAnchors(patch.anchors, key: target.key, from: target.anchor.bodyDigest)
            let saved = try Ledger(home: ledger.home)
            #expect(saved[prior.id] == prior && saved[outside.id] == outside)
            #expect(saved[neighbor.id]?.state == .reserved && saved[neighbor.id]?.anchor == adjacent)
            let updated = try #require(saved[target.id])
            let reopen = try Patch(body: patch.body, binding: updated, ledger: saved, desiredChecked: false)
            #expect(reopen.body.utf8.elementsEqual(Sample.pair.utf8))
            #expect(reopen.anchors == [neighbor.id: first.anchor, target.id: target.anchor])
        }
    }

    @Test func candidateAmbiguityAndMissingOrInvalidSourceNeverProduceAPatch() throws {
        try isolated { empty, target in
            let ledger = try empty.insert(target)
            let edits = [Sample.single.precomposedStringWithCanonicalMapping, Sample.single + "\n",
                         Sample.single + "\r" + Sample.pending, Sample.prior, "", Sample.single + "\0"]
            for body in edits {
                #expect(throws: Problem.self) {
                    try Patch(body: body, binding: target, ledger: ledger, desiredChecked: true)
                }
            }
            try ledger.check()
        }
    }

    @Test func onlyCurrentBoundRecordCanChangeState() throws {
        try isolated { empty, target in
            func reject(_ binding: Binding, in ledger: Ledger, desired: Bool = true) {
                #expect(throws: Problem.self) {
                    try Patch(body: Sample.single, binding: binding, ledger: ledger, desiredChecked: desired)
                }
            }
            reject(target, in: empty)
            var reserved = target
            reserved.state = .reserved
            let pending = try empty.insert(reserved)
            reject(reserved, in: pending)
            reject(target, in: pending)
            let saved = try pending.update(target, replacing: reserved)
            reject(target, in: saved, desired: false)
            var replaced = target
            let replacement = UUID()
            replaced.task = .local(id: replacement)
            replaced.reviewIdentity = replacement
            reject(replaced, in: saved)
            let restored = try saved.unlink(target).insert(target)
            try #require(restored.rows == saved.rows)
            reject(target, in: saved)
            try restored.check()
        }
    }

    @Test func incorrectNeighborEvidenceBlocksTheWholeEditionRefresh() throws {
        try isolated(Sample.pair) { empty, target in
            let first = try #require(Locator.parse(Sample.pair).first).anchor
            let inconsistent = MeetingActionAnchor(lineNumber: first.lineNumber, bodyDigest: first.bodyDigest,
                titleDigest: first.titleDigest, contextDigest: target.anchor.contextDigest, duplicate: first.duplicate)
            try #require(inconsistent != first)
            let neighbor = Binding(occurrence: target.occurrence, key: target.key, anchor: inconsistent,
                                   task: .local(id: UUID()))
            let ledger = try empty.insert(target).insert(neighbor)
            #expect(throws: Problem.self) {
                try Patch(body: Sample.pair, binding: target, ledger: ledger, desiredChecked: true)
            }
            try ledger.check()
        }
    }

    @Test func existingClaimOnResultingEditionStopsPreviewBeforeRefresh() throws {
        try isolated { empty, target in
            let result = try #require(Locator.parse(Sample.heading + Sample.checked).first)
            let identity = UUID()
            let conflict = Binding(occurrence: target.occurrence, key: target.key, anchor: result.anchor,
                                   task: .local(id: identity), reviewIdentity: identity, state: .bound)
            let ledger = try empty.insert(conflict).insert(target)
            #expect(throws: Problem.self) {
                try Patch(body: Sample.single, binding: target, ledger: ledger, desiredChecked: true)
            }
            try ledger.check()
        }
    }
}
