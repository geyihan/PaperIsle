import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("会议行动项本机关联记录")
struct MeetingActionLedgerTests {
    private typealias Ledger = MeetingActionLedger
    private typealias Rule = MeetingActionLedgerPolicy
    private typealias Row = MeetingActionBinding
    private typealias Anchor = MeetingActionAnchor

    private enum Sample {
        static let title = "复核合成样本"
        static let body = MeetingNotePolicy.actions + "\n- [ ] " + title
        static let pair = body + "\n- [ ] 归档合成报告"
        static let line = body.components(separatedBy: .newlines).count
        static let bodyDigest = LibraryFormat.sha(Data(body.utf8))
        static let titleDigest = LibraryFormat.sha(Data(title.utf8))
        static let contextDigest = LibraryFormat.sha(Data(MeetingNotePolicy.actions.utf8))
        static let project = "sample-project", customer = "sample-folder", remote = "sample-task"
        static let previousInstance = remote + ".1"
        static let malformed = "invalid/identifier"
        static let oversized = String(repeating: "a", count: TaskLinkPolicy.maxID + 1)
        static let deepPath = (.zero...PlanPolicy.maxDepth).map { String($0) }
        static let padding = UInt8(ascii: " ")

        static func anchor(_ lineNumber: Int = line, body: String = bodyDigest,
                           title: String = titleDigest, context: String = contextDigest) -> Anchor {
            Anchor(lineNumber: lineNumber, bodyDigest: body, titleDigest: title,
                   contextDigest: context, duplicate: false)
        }
    }

    private struct Archive: Encodable {
        var schema = Rule.schema
        let revision = UUID()
        let rows: [Row]
    }

    private func isolated(_ run: (URL, URL, Row) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let source = try MeetingFixture.row(MeetingFixture.start)
        let key = EntryKey(library: UUID(), document: UUID())
        let row = Row(occurrence: source.id, key: key, anchor: Sample.anchor(), task: .local(id: UUID()))
        try run(home, home.appending(path: Rule.file), row)
    }

    @Test func localReservationSurvivesRestartAndUnlinksOnlyItsNode() throws {
        try isolated { home, file, row in
            let empty = try Ledger(home: home)
            #expect(empty.rows.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let pending = try empty.insert(row)
            #expect(pending[row.id]?.state == .reserved)
            let reopened = try Ledger(home: home)
            #expect(reopened[row.id] == row)
            var bound = row
            bound.state = .bound
            if case let .local(id) = row.task { bound.reviewIdentity = id }
            let saved = try reopened.update(bound, replacing: row)
            let next = Row(occurrence: row.occurrence, key: row.key, anchor: Sample.anchor(Sample.line + 1),
                           task: .local(id: UUID()))
            let both = try saved.insert(next)
            #expect(try Ledger(home: home)[row.id] == bound)
            #expect(throws: Problem.self) { try both.unlink(row) }
            #expect(throws: Problem.self) { try both.update(row, replacing: bound) }
            let remaining = try both.unlink(bound)
            #expect(remaining[row.id] == nil && remaining[next.id] == next)
            #expect(try Ledger(home: home).rows == [next])
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains(Sample.title))
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == [Rule.file])
        }
    }

    @Test func scopeRequiresEvidenceOfCustomerMembership() throws {
        try isolated { home, _, row in
            var scoped = row
            scoped.projectID = Sample.project
            scoped.customerID = "customer"
            let ledger = try Ledger(home: home)
            #expect(throws: Problem.self) { try ledger.insert(scoped) }
            scoped.folderPath = ["another"]
            #expect(throws: Problem.self) { try ledger.insert(scoped) }
            scoped.folderPath = ["customer"]
            try scoped.validate()
        }
    }

    @Test func onlyMatchingRemoteReservationAcceptsReceipt() throws {
        try isolated { home, file, seed in
            let link = UUID()
            var row = seed
            row.task = .remote(linkID: link, remoteID: nil)
            row.projectID = Sample.project
            row.folderPath = [Sample.customer]
            row.customerID = Sample.customer
            _ = try Ledger(home: home).insert(row)
            let pending = try Ledger(home: home)
            #expect(pending[row.id] == row)
            var bound = row
            bound.state = .bound
            bound.task = .remote(linkID: link, remoteID: Sample.remote)
            bound.reviewIdentity = UUID()
            var swapped = bound
            swapped.task = .remote(linkID: UUID(), remoteID: Sample.remote)
            #expect(throws: Problem.self) { try pending.update(swapped, replacing: row) }
            let saved = try pending.update(bound, replacing: row)
            let before = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try saved.update(bound, replacing: row) }
            #expect(throws: Problem.self) { try saved.update(row, replacing: bound) }
            for task in [MeetingActionTask.local(id: link), .remote(linkID: link, remoteID: UUID().uuidString)] {
                var invalid = bound
                invalid.task = task
                #expect(throws: Problem.self) { try saved.update(invalid, replacing: bound) }
            }
            #expect(try Data(contentsOf: file) == before)
            #expect(try Ledger(home: home)[row.id] == bound)
        }
    }

    @Test func occurrenceDocumentLineAndExecutionIdentitiesCannotCollide() throws {
        try isolated { home, file, seed in
            let link = UUID()
            var row = seed
            row.state = .bound
            row.task = .remote(linkID: link, remoteID: Sample.remote)
            row.reviewIdentity = UUID()
            let saved = try Ledger(home: home).insert(row)
            let bytes = try Data(contentsOf: file)
            let other = try MeetingFixture.row(MeetingFixture.start, calendar: UUID().uuidString)
            let key = EntryKey(library: UUID(), document: row.key.document)
            let local = MeetingActionTask.local(id: UUID())
            let second = Sample.anchor(Sample.line + 1)
            let conflicts = [
                Row(id: row.id, occurrence: row.occurrence, key: row.key, anchor: second, task: local),
                Row(occurrence: row.occurrence, key: key, anchor: second, task: local),
                Row(occurrence: other.id, key: row.key, anchor: second, task: local),
                Row(occurrence: row.occurrence, key: row.key, anchor: row.anchor, task: local),
                Row(occurrence: other.id, key: key, anchor: second, task: .remote(linkID: link, remoteID: nil)),
                Row(occurrence: other.id, key: key, anchor: second,
                    task: .remote(linkID: UUID(), remoteID: Sample.remote), state: .bound),
                Row(occurrence: other.id, key: key, anchor: second, task: .remote(linkID: UUID(),
                    remoteID: UUID().uuidString), reviewIdentity: row.reviewIdentity, state: .bound)
            ]
            for conflict in conflicts {
                #expect(throws: Problem.self) { try saved.insert(conflict) }
                #expect(try Data(contentsOf: file) == bytes)
            }
            let allowed = Row(occurrence: other.id, key: key, anchor: row.anchor, task: local)
            let two = try saved.insert(allowed)
            let repeated = Row(occurrence: row.occurrence, key: row.key, anchor: second, task: local)
            #expect(throws: Problem.self) { try two.insert(repeated) }
            #expect(try Ledger(home: home)[allowed.id] == allowed)
        }
    }

    @Test func invalidIdentifiersAnchorsReceiptsAndFolderPathsNeverCreateAnArchive() throws {
        try isolated { home, file, row in
            let ledger = try Ledger(home: home)
            func reject(_ change: (inout Row) -> Void) {
                var invalid = row
                change(&invalid)
                #expect(throws: Problem.self) { try ledger.insert(invalid) }
            }
            let invalidOccurrence = Row(occurrence: Sample.malformed, key: row.key, anchor: row.anchor, task: row.task)
            #expect(throws: Problem.self) { try ledger.insert(invalidOccurrence) }
            for anchor in [Sample.anchor(.zero), Sample.anchor(PlanPolicy.maxMarkdownLine + 1),
                           Sample.anchor(body: ""), Sample.anchor(title: Sample.malformed),
                           Sample.anchor(context: Sample.titleDigest.uppercased())] {
                reject { $0.anchor = anchor }
            }
            for id in ["", Sample.malformed, Sample.previousInstance, Sample.oversized] {
                reject { $0.projectID = id }
                reject { $0.projectID = Sample.project; $0.customerID = id }
                reject { $0.projectID = Sample.project; $0.folderPath = [id] }
                reject { $0.task = .remote(linkID: UUID(), remoteID: id); $0.state = .bound }
            }
            reject { $0.reviewIdentity = UUID() }
            reject { $0.task = .remote(linkID: UUID(), remoteID: nil); $0.reviewIdentity = UUID() }
            reject { $0.task = .remote(linkID: UUID(), remoteID: nil); $0.state = .bound }
            reject { $0.task = .remote(linkID: UUID(), remoteID: Sample.remote) }
            reject { $0.folderPath = [] }
            reject { $0.customerID = Sample.customer }
            reject { $0.projectID = Sample.project; $0.folderPath = []; $0.customerID = Sample.customer }
            reject { $0.projectID = Sample.project; $0.folderPath = [Sample.customer, Sample.customer] }
            reject { $0.projectID = Sample.project; $0.folderPath = Sample.deepPath }
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func anchorRefreshIsAtomicAndPreservesUnrelatedBindings() throws {
        try isolated { home, file, seed in
            let before = try MeetingActionLocator.parse(Sample.pair)
            let toggle = try #require(ChecklistParser.tasks(in: Sample.pair).first)
            let after = try MeetingActionLocator.parse(toggle.toggled(in: Sample.pair))
            var first = seed
            first.anchor = try #require(before.first?.anchor)
            first.state = .bound
            var second = Row(occurrence: first.occurrence, key: first.key, anchor: try #require(before.last?.anchor),
                             task: .remote(linkID: UUID(), remoteID: Sample.remote), state: .bound)
            let other = try MeetingFixture.row(calendar: UUID().uuidString)
            let outside = Row(occurrence: other.id, key: EntryKey(library: first.key.library, document: UUID()),
                              anchor: first.anchor, task: .local(id: UUID()))
            let saved = try Ledger(home: home).insert(first).insert(second).insert(outside)
            let bytes = try Data(contentsOf: file)
            let source = first.anchor.bodyDigest
            let a = try #require(after.first?.anchor), b = try #require(after.last?.anchor)
            let valid = [first.id: a, second.id: b]
            let wrongLine = Sample.anchor(b.lineNumber + 1, body: b.bodyDigest, title: b.titleDigest)
            let wrongTitle = Sample.anchor(b.lineNumber, body: b.bodyDigest, title: a.titleDigest)
            let invalid: [[UUID: Anchor]] = [
                [:], [first.id: a, UUID(): b], [first.id: a, outside.id: a],
                [first.id: a, second.id: wrongLine], [first.id: a, second.id: wrongTitle],
                [first.id: a, second.id: second.anchor]
            ]
            for changes in invalid {
                #expect(throws: Problem.self) { try saved.refreshAnchors(changes, key: first.key, from: source) }
            }
            #expect(throws: Problem.self) { try saved.refreshAnchors(valid, key: first.key, from: a.bodyDigest) }
            #expect(throws: Problem.self) {
                try saved.refreshAnchors(valid, key: first.key, from: source) { throw MeetingPolicy.unavailable }
            }
            try saved.check()
            #expect(try Data(contentsOf: file) == bytes)
            _ = try saved.refreshAnchors(valid, key: first.key, from: source)
            first.anchor = a
            second.anchor = b
            let restored = try Ledger(home: home)
            #expect(restored[first.id] == first && restored[second.id] == second)
            #expect(restored[outside.id] == outside)
            #expect(throws: Problem.self) { try saved.check() }
        }
    }

    @Test func staleSnapshotsAndFailedRechecksPreserveTheLatestRevision() throws {
        try isolated { home, file, row in
            let empty = try Ledger(home: home)
            let revoked: () throws -> Void = { throw MeetingPolicy.unavailable }
            #expect(throws: Problem.self) { try empty.insert(row, verify: revoked) }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let initial = try empty.insert(row)
            #expect(throws: Problem.self) { try empty.check() }
            #expect(throws: Problem.self) { try empty.insert(row) }
            let baseline = try Data(contentsOf: file)
            var bound = row
            bound.state = .bound
            #expect(throws: Problem.self) { try initial.update(bound, replacing: row, verify: revoked) }
            #expect(throws: Problem.self) { try initial.unlink(row, verify: revoked) }
            _ = try LocalArchiveFile<Rule>(home: home).exclusively {
                #expect(throws: Problem.self) { try initial.unlink(row) }
            }
            #expect(try Data(contentsOf: file) == baseline)
            // Another window removes and then reinstates an identical row.
            let reinstated = try Ledger(home: home).unlink(row).insert(row)
            #expect(reinstated.rows == initial.rows)
            let changed = try Data(contentsOf: file)
            #expect(changed != baseline)
            #expect(throws: Problem.self) { try initial.check() }
            #expect(throws: Problem.self) { try initial.update(bound, replacing: row) }
            #expect(throws: Problem.self) { try initial.unlink(row) }
            #expect(try Data(contentsOf: file) == changed)
            try reinstated.check()
        }
    }

    @Test func damagedFutureOrInconsistentArchivesAreNeverOverwritten() throws {
        try isolated { home, file, row in
            let saved = try Ledger(home: home).insert(row)
            let encoder = JSONEncoder()
            let original = try Data(contentsOf: file)
            let state = String(decoding: try encoder.encode(row.state), as: UTF8.self)
            let unknown = String(decoding: original, as: UTF8.self).replacingOccurrences(of: state,
                with: String(decoding: try encoder.encode(Sample.malformed), as: UTF8.self))
            var invalid = row
            invalid.anchor = Sample.anchor(.zero)
            var deep = row
            deep.projectID = Sample.project
            deep.folderPath = Sample.deepPath
            let cases = [
                Data(), Data(original.dropLast()), Data(unknown.utf8),
                try encoder.encode(Archive(schema: Rule.schema + 1, rows: [row])),
                try encoder.encode(Archive(rows: [row, row])),
                try encoder.encode(Archive(rows: [deep])),
                try encoder.encode(Archive(rows: [invalid]))
            ]
            for data in cases {
                try data.write(to: file, options: .atomic)
                #expect(throws: Problem.self) { try Ledger(home: home) }
                #expect(throws: Problem.self) { try saved.unlink(row) }
                #expect(try Data(contentsOf: file) == data)
            }
            try original.write(to: file, options: .atomic)
            #expect(try Ledger(home: home)[row.id] == row)
        }
    }

    @Test func recordAndByteLimitsRejectOnlyTheExcessAndPreserveExistingRows() throws {
        try isolated { home, file, seed in
            func makeRow(_ index: Int) -> Row {
                Row(occurrence: seed.occurrence, key: seed.key, anchor: Sample.anchor(Sample.line + index),
                    task: .local(id: UUID()))
            }
            let rows = (.zero..<Rule.maxEntries).map(makeRow)
            let extra = makeRow(Rule.maxEntries)
            let encoder = JSONEncoder()
            let bytes = try encoder.encode(Archive(rows: rows))
            try #require(bytes.count <= Rule.maxBytes)
            try bytes.write(to: file)
            let full = try Ledger(home: home)
            #expect(full.rows.count == Rule.maxEntries)
            #expect(throws: Problem.self) { try full.insert(extra) }
            #expect(try Data(contentsOf: file) == bytes)
            let first = try #require(rows.first)
            let replaced = try full.unlink(first).insert(extra)
            #expect(replaced.rows.count == Rule.maxEntries && replaced[extra.id] == extra)
            let tooMany = try encoder.encode(Archive(rows: rows + [extra]))
            try #require(tooMany.count <= Rule.maxBytes)
            try tooMany.write(to: file)
            #expect(throws: Problem.self) { try Ledger(home: home) }
            #expect(try Data(contentsOf: file) == tooMany)
            // Keep the JSON valid so this failure specifically requires a byte limit.
            var oversized = try encoder.encode(Archive(rows: [seed]))
            oversized.append(Data(repeating: Sample.padding, count: Rule.maxBytes + 1 - oversized.count))
            try oversized.write(to: file)
            #expect(throws: Problem.self) { try Ledger(home: home) }
            #expect(try Data(contentsOf: file) == oversized)
        }
    }

    @Test func pendingReceiptsAndReviewIdentitiesConsumeCapacityBeforeDispatch() throws {
        try isolated { home, file, seed in
            let folders = (.zero..<PlanPolicy.maxDepth).map { index in
                String(index).padding(toLength: TaskLinkPolicy.maxID, withPad: Sample.customer, startingAt: .zero)
            }
            func pending(_ offset: Int) -> Row {
                Row(occurrence: seed.occurrence, key: seed.key,
                    anchor: Sample.anchor(PlanPolicy.maxMarkdownLine - offset),
                    task: .remote(linkID: UUID(), remoteID: nil), projectID: Sample.project, folderPath: folders)
            }
            let encoder = JSONEncoder()
            // With equal-width line numbers the second row adds exactly one record and its separator.
            let one = try encoder.encode(Archive(rows: [pending(.zero)])).count
            let increment = try encoder.encode(Archive(rows: [pending(.zero), pending(1)])).count - one
            let allowance = Rule.identityBytes + Rule.receiptBytes
            let count = (Rule.maxBytes - one + increment) / (increment + allowance)
            try #require(count > .zero && count < Rule.maxEntries)
            let rows = (.zero..<count).map(pending)
            let baseline = try encoder.encode(Archive(rows: rows))
            let extra = pending(count)
            let proposed = try encoder.encode(Archive(rows: rows + [extra]))
            try #require(baseline.count + count * allowance <= Rule.maxBytes)
            try #require(proposed.count <= Rule.maxBytes && proposed.count + (count + 1) * allowance > Rule.maxBytes)
            try baseline.write(to: file)
            let ledger = try Ledger(home: home)
            var verified = false
            #expect(throws: Problem.self) { try ledger.insert(extra) { verified = true } }
            #expect(!verified)
            #expect(try Data(contentsOf: file) == baseline)
        }
    }
}
