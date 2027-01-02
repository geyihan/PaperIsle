import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite struct ProjectPeriodArchiveTests {
    private let localID = "\(PlanPolicy.localPrefix)alpha123"
    private let remoteID = "kP3mQ9xR2vL"

    private func makeHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper-isle-periods-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func localDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) throws -> Date {
        var cal = PlanPolicy.calendar
        cal.timeZone = .current
        return try #require(cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
    }

    private func writePrivate(_ data: Data, to home: URL) -> URL {
        let url = home.appendingPathComponent("project-periods.json")
        let created = FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        #expect(created)
        return url
    }

    @Test func readDoesNotCreateFiles() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = ProjectPeriodArchive(home: home)
        let snapshot = try archive.read()
        #expect(snapshot.records(for: localID).isEmpty)
        let items = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
        #expect(items.isEmpty)
    }

    @Test func savesHistoryIsolationAndNonMondayRoundTrip() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = ProjectPeriodArchive(home: home)
        let wed = try localDate(2026, 1, 7, hour: 15)
        let sat = try localDate(2026, 1, 17, hour: 21)
        let midStart = try localDate(2026, 2, 4, hour: 9)
        let midEnd = try localDate(2026, 2, 12, hour: 18)

        var snap = try archive.read()
        snap = try archive.save(projectID: localID, start: wed, end: sat, note: "  第一行\n  第二行  ", replacing: snap)
        snap = try archive.save(projectID: remoteID, start: midStart, end: midEnd, note: "remote review", replacing: snap)
        snap = try archive.save(projectID: localID, start: wed, end: sat, note: "补充复盘", replacing: snap)

        let reloaded = try ProjectPeriodArchive(home: home).read()
        let localRecords = reloaded.records(for: localID)
        let remoteRecords = reloaded.records(for: remoteID)
        #expect(localRecords.count == 2)
        #expect(localRecords[0].note == "补充复盘")
        #expect(localRecords[1].note == "第一行\n  第二行")
        #expect(remoteRecords.count == 1)
        #expect(remoteRecords[0].note == "remote review")

        let expectedLatest = try #require(snap.records(for: localID).first)
        #expect(localRecords[0].savedAt == expectedLatest.savedAt)
        var cal = PlanPolicy.calendar
        cal.timeZone = .current
        let startDay = cal.dateComponents([.year, .month, .day], from: localRecords[0].start)
        let endDay = cal.dateComponents([.year, .month, .day], from: localRecords[0].end)
        #expect(startDay.year == 2026 && startDay.month == 1 && startDay.day == 7)
        #expect(endDay.year == 2026 && endDay.month == 1 && endDay.day == 17)
    }

    @Test func noOpDoesNotRewriteArchive() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = ProjectPeriodArchive(home: home)
        let wed = try localDate(2026, 1, 7)
        let sat = try localDate(2026, 1, 17)

        let initial = try archive.read()
        let saved = try archive.save(projectID: localID, start: wed, end: sat, note: "保留备注", replacing: initial)
        let fileURL = home.appendingPathComponent("project-periods.json")
        let beforeData = try Data(contentsOf: fileURL)
        let beforeAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let beforeInode = try #require(beforeAttrs[.systemFileNumber] as? NSNumber)

        let afterNil = try archive.save(projectID: localID, start: wed, end: sat, note: nil, replacing: saved)
        let afterBlank = try archive.save(projectID: localID, start: wed, end: sat, note: " \t\n ", replacing: afterNil)
        #expect(afterBlank.records(for: localID).count == 1)
        #expect(afterBlank.records(for: localID).first?.note == "保留备注")

        let afterData = try Data(contentsOf: fileURL)
        let afterAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let afterInode = try #require(afterAttrs[.systemFileNumber] as? NSNumber)
        #expect(afterData == beforeData)
        #expect(afterInode == beforeInode)
    }

    @Test func rejectsStaleSnapshotAndForeignDirectory() throws {
        let homeA = try makeHome()
        defer { try? FileManager.default.removeItem(at: homeA) }
        let homeB = try makeHome()
        defer { try? FileManager.default.removeItem(at: homeB) }
        let archiveA = ProjectPeriodArchive(home: homeA)
        let archiveB = ProjectPeriodArchive(home: homeB)
        let start = try localDate(2026, 1, 7)
        let end = try localDate(2026, 1, 10)

        let emptyA = try archiveA.read()
        let emptyB = try archiveB.read()
        _ = try archiveA.save(projectID: localID, start: start, end: end, note: nil, replacing: emptyA)
        #expect(throws: Problem.self) { _ = try archiveA.save(projectID: localID, start: start, end: end, note: "conflict", replacing: emptyA) }
        #expect(throws: Problem.self) { _ = try archiveA.save(projectID: localID, start: start, end: end, note: "foreign", replacing: emptyB) }
        #expect(try archiveA.read().records(for: localID).count == 1)
    }

    @Test func rejectsInvalidInputsAndEnforcesMaxDays() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = ProjectPeriodArchive(home: home)
        var cal = PlanPolicy.calendar
        cal.timeZone = .current
        let start = try localDate(2020, 3, 4)
        let maxEnd = try #require(cal.date(byAdding: .day, value: ProjectPeriodArchive.maxDays - 1, to: start))
        let overEnd = try #require(cal.date(byAdding: .day, value: ProjectPeriodArchive.maxDays, to: start))
        let prev = try localDate(2020, 3, 3)
        let snap = try archive.read()

        for badID in [PlanProjection.unassigned, "", "bad id"] {
            #expect(throws: Problem.self) { _ = try archive.save(projectID: badID, start: start, end: start, note: nil, replacing: snap) }
        }
        #expect(throws: Problem.self) { _ = try archive.save(projectID: localID, start: start, end: prev, note: nil, replacing: snap) }
        #expect(throws: Problem.self) { _ = try archive.save(projectID: localID, start: Date(timeIntervalSinceReferenceDate: .nan), end: start, note: nil, replacing: snap) }
        #expect(throws: Problem.self) { _ = try archive.save(projectID: localID, start: start, end: Date(timeIntervalSinceReferenceDate: .infinity), note: nil, replacing: snap) }
        #expect(throws: Problem.self) { _ = try archive.save(projectID: localID, start: start, end: start, note: "bad\u{0007}note", replacing: snap) }
        #expect(throws: Problem.self) { _ = try archive.save(projectID: localID, start: start, end: start, note: String(repeating: "a", count: ProjectPeriodArchive.maxNote + 1), replacing: snap) }
        #expect(throws: Problem.self) { _ = try archive.save(projectID: localID, start: start, end: overEnd, note: nil, replacing: snap) }

        let singleDay = try archive.save(projectID: localID, start: start, end: start, note: nil, replacing: snap)
        let maxSpan = try archive.save(projectID: localID, start: start, end: maxEnd, note: nil, replacing: singleDay)
        #expect(maxSpan.records(for: localID).count == 2)
    }

    @Test func preservesCorruptAndUnknownSchemaFiles() throws {
        let corruptHome = try makeHome()
        defer { try? FileManager.default.removeItem(at: corruptHome) }
        let corruptArchive = ProjectPeriodArchive(home: corruptHome)
        let emptyBefore = try corruptArchive.read()
        let corruptBytes = Data("not-json".utf8)
        let corruptURL = writePrivate(corruptBytes, to: corruptHome)
        #expect(throws: Problem.self) { _ = try corruptArchive.read() }
        let start = try localDate(2026, 1, 7)
        #expect(throws: Problem.self) { _ = try corruptArchive.save(projectID: localID, start: start, end: start, note: "x", replacing: emptyBefore) }
        #expect(try Data(contentsOf: corruptURL) == corruptBytes)

        let futureHome = try makeHome()
        defer { try? FileManager.default.removeItem(at: futureHome) }
        let futureBytes = Data("{\"schema\":99,\"records\":[]}".utf8)
        let futureURL = writePrivate(futureBytes, to: futureHome)
        #expect(throws: Problem.self) { _ = try ProjectPeriodArchive(home: futureHome).read() }
        #expect(try Data(contentsOf: futureURL) == futureBytes)
    }
}
