import CoreGraphics
import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
struct OCRServiceTests {
    private struct Fixture {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let first: Library
        let second: Library
        var shelves: [Shelf] { [Shelf(library: first, mode: .local), Shelf(library: second, mode: .readOnly)] }

        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            let input = home.appending(path: "影印.pdf")
            var rect = CGRect(x: 0, y: 0, width: 320, height: 180)
            let output = try #require(CGContext(input as CFURL, mediaBox: &rect, nil))
            output.beginPDFPage(nil)
            output.endPDFPage()
            output.closePDF()
            let a = try LibraryStore.create(at: home.appending(path: "一"), name: "一")
            let b = try LibraryStore.create(at: home.appending(path: "二"), name: "二")
            first = try LibraryStore.save(Document(title: "收据", body: ""), in: a, importing: [input])
            second = try LibraryStore.save(Document(title: "附件", body: ""), in: b, importing: [input])
        }
        func distinctItems() throws -> [Shelf] {
            let input = home.appending(path: "新原件.pdf")
            var rect = CGRect(x: 0, y: 0, width: 640, height: 360)
            let output = try #require(CGContext(input as CFURL, mediaBox: &rect, nil))
            output.beginPDFPage(nil)
            output.endPDFPage()
            output.closePDF()
            let updated = try LibraryStore.save(Document(title: "另一份", body: ""), in: first, importing: [input])
            return [Shelf(library: updated, mode: .local)]
        }

        func cleanup() { try? FileManager.default.removeItem(at: home) }
    }

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var runs = 0
        var calls: Int { lock.withLock { runs } }

        func engine(_ behavior: Mode = .normal) -> OCRService.Engine {
            { [self] _, source, progress in
                lock.withLock { runs += 1 }
                progress(0, 1)
                switch behavior {
                case .fail: throw Problem("模拟单份失败")
                case .wait:
                    let until = ContinuousClock.now + .seconds(5)
                    while ContinuousClock.now < until {
                        try Task.checkCancellation()
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    throw Problem("测试等待超时")
                case .normal, .wrong, .empty: break
                }
                progress(1, 1)
                let pages = behavior == .empty ? [] : [OCRPage(number: 1, text: "本机收据存根")]
                return try OCRRecord(digest: source.digest, kind: behavior == .wrong ? .image : .pdf,
                                     pageCount: 1, pages: pages)
            }
        }

        enum Mode { case normal, fail, wait, wrong, empty }
    }

    private func start(_ f: Fixture, _ probe: Probe, mode: Probe.Mode = .normal) async throws -> (OCRService, OCRInventory) {
        let service = OCRService(cache: OCRCache(home: f.home), engine: probe.engine(mode))
        service.synchronize(f.shelves)
        await service.worker?.value
        #expect(service.issue == nil)
        return (service, try #require(service.inventory))
    }

    @Test func persistsOnceAcrossLibrariesWithoutChangingSourceThenRemovesLastReference() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let before = try Data(contentsOf: f.first.root.appending(path: Policy.manifest))
        let probe = Probe()
        let (service, list) = try await start(f, probe)
        let ids = list.items.map(\.id)
        service.recognize(ids, version: list.id)
        await service.worker?.value
        #expect(probe.calls == 1)
        #expect(!service.busy)
        #expect(service.index.records.count == 1)
        #expect(try Data(contentsOf: f.first.root.appending(path: Policy.manifest)) == before)
        #expect(try LibraryStore.load(at: f.second.root).documents == f.second.documents)
        let (reboot, next) = try await start(f, probe)
        #expect(reboot.index.records == service.index.records)
        reboot.recognize(ids, version: next.id)
        #expect(reboot.worker == nil)
        #expect(probe.calls == 1)
        reboot.synchronize([f.shelves[1]])
        await reboot.worker?.value
        #expect(reboot.index.records.count == 1)
        reboot.synchronize([])
        await reboot.worker?.value
        #expect(reboot.index.records.isEmpty)
        #expect(try await OCRCache(home: f.home).load(retaining: list.digests).isEmpty)
    }

    @Test func disconnectedFirstReferenceFallsBackOnlyWithinSelection() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let probe = Probe()
        let (service, list) = try await start(f, probe)
        try FileManager.default.removeItem(at: f.first.root)
        let keys = list.items.map(\.id)
        service.recognize([keys[0]], version: list.id)
        await service.worker?.value
        #expect(probe.calls == 0)
        #expect(service.failures.count == 1)
        service.recognize(keys, version: list.id)
        await service.worker?.value
        #expect(probe.calls == 1)
        #expect(service.index.records.count == 1)
        #expect(service.failures.isEmpty)
        service.remove([keys[1]], version: list.id)
        await service.worker?.value
        #expect(service.index.records.isEmpty)
        #expect(try LibraryStore.load(at: f.second.root).documents == f.second.documents)
    }

    @Test func unsuccessfulRebuildAndCancellationPreserveLastValidResult() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let seed = Probe()
        let (initial, inventory) = try await start(f, seed)
        let ids = inventory.items.map(\.id)
        initial.recognize(ids, version: inventory.id)
        await initial.worker?.value
        for mode in [Probe.Mode.wrong, .fail, .wait] {
            let worker = Probe()
            let (service, list) = try await start(f, worker, mode: mode)
            service.recognize(ids, version: list.id, rebuild: true)
            if mode == .wait {
                let until = ContinuousClock.now + .seconds(3)
                while worker.calls == 0 && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
                #expect(worker.calls == 1)
                service.cancel()
            }
            await service.worker?.value
            #expect(!service.busy)
            #expect(service.failures.isEmpty == (mode == .wait))
            #expect(service.index.records == initial.index.records)
            #expect(try await OCRCache(home: f.home).load(retaining: list.digests) == initial.index.records)
        }
    }

    @Test func emptyRecognitionIsCachedAndExplicitClearLeavesFilesUnchanged() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let probe = Probe()
        let (service, list) = try await start(f, probe, mode: .empty)
        let selected = try #require(list.items.first)
        service.recognize([selected.id], version: UUID())
        #expect(service.issue != nil)
        #expect(probe.calls == 0)
        service.recognize([selected.id], version: list.id)
        await service.worker?.value
        #expect(service.status(selected) == .empty)
        service.recognize([selected.id], version: list.id)
        #expect(probe.calls == 1)
        service.clear()
        await service.worker?.value
        #expect(service.status(selected) == .pending)
        #expect(try await OCRCache(home: f.home).load(retaining: list.digests).isEmpty)
        #expect(try LibraryStore.load(at: f.first.root).revision == f.first.revision)
    }

    @Test func cancellationKeepsOnlyCompletedOriginalsInMultiFileBatch() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let probe = Probe()
        let service = OCRService(cache: OCRCache(home: f.home), engine: { data, source, progress in
            let action = probe.engine(probe.calls == 0 ? .normal : .wait)
            return try action(data, source, progress)
        })
        service.synchronize(try f.distinctItems())
        await service.worker?.value
        let inventory = try #require(service.inventory)
        let jobs = inventory.items
        #expect(jobs.count == 2)
        service.recognize(jobs.map(\.id), version: inventory.id)
        let until = ContinuousClock.now + .seconds(3)
        while probe.calls < 2 && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.calls == 2)
        service.cancel()
        await service.worker?.value
        let kept = try await OCRCache(home: f.home).load(retaining: inventory.digests)
        #expect(kept == service.index.records)
        #expect(kept.count == 1)
        #expect(kept[jobs[0].digest] != nil)
        #expect(kept[jobs[1].digest] == nil)
        #expect(service.failures.isEmpty)
    }

    @Test func cacheUnavailableStopsBeforeRunningRemainingJobs() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let probe = Probe()
        let service = OCRService(cache: OCRCache(home: f.home), engine: probe.engine())
        service.synchronize(try f.distinctItems())
        await service.worker?.value
        let inventory = try #require(service.inventory)
        let marker = f.home.appending(path: OCRCachePolicy.folder)
        let content = Data("占用缓存位置".utf8)
        try content.write(to: marker)
        service.recognize(inventory.items.map(\.id), version: inventory.id)
        await service.worker?.value
        #expect(probe.calls == 1)
        #expect(service.index.records.isEmpty)
        #expect(service.failures.count == 1)
        #expect(service.issue != nil)
        #expect(try Data(contentsOf: marker) == content)
    }

    @Test func switchingSnapshotsCancelsRecognitionAndRejectsOldRows() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let probe = Probe()
        let (service, list) = try await start(f, probe, mode: .wait)
        let ids = list.items.map(\.id)
        service.recognize(ids, version: list.id)
        let old = service.worker
        service.synchronize([f.shelves[0]])
        await service.worker?.value
        await old?.value
        #expect(service.index.records.isEmpty)
        #expect(service.inventory?.items.count == 1)
        #expect(!service.busy)
        service.recognize(ids, version: list.id)
        #expect(service.issue != nil)
        #expect(service.worker == nil)
    }
}
