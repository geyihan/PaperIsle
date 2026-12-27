import SwiftUI
import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
enum PDFPanelFixture {
    static func run(_ action: (Workspace, Entry, Clipping) async throws -> Void) async throws {
        try await CitationFixture.run(mounted: true) { model, _, source in
            let original = model.files.home.appending(path: "三页原件.pdf")
            try PDFOriginalFixture.bytes().write(to: original)
            let fresh = try LibraryStore.importFiles([ImportFile(url: original)], into: source.library)
            let doc = try #require(fresh.documents.first(where: { !$0.sources.isEmpty }))
            let key = EntryKey(library: fresh.id, document: doc.id)
            model.refresh()
            try await settle(PDFOriginalSession(), model)
            let entry = try #require(model.materialEntry(key))
            let file = try #require(entry.doc.sources.first)
            let page = ReadingPage(entry: entry, sourceID: file.id)
            let span = (page.text as NSString).range(of: PDFOriginalFixture.phrase, options: .backwards)
            var item = try ClippingAnchor.capture(entry: entry, page: page, selection: span)
            item.note = "核对第三页的第二处引文"
            try model.clippings.save(item)
            model.panel = .clippings(nil)
            try await action(model, entry, item)
        }
    }

    static func settle(_ session: PDFOriginalSession, _ model: Workspace) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while session.busy || model.inProgress || model.busySearching {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
@Suite("PDF 原页摘录窗口")
struct PDFOriginalPanelTests {
    @Test func revealRejectsExternalReplacementWithoutLosingClipping() async throws {
        try await PDFPanelFixture.run { model, entry, item in
            let source = try #require(entry.doc.sources.first)
            let file = try LibraryStore.sourceURL(source, in: entry.library)
            try Data("invalid".utf8).write(to: file, options: .atomic)
            await #expect(throws: Problem.self) { try await ClippingDestination.reveal(item, in: model) }
            #expect(model.clippingTarget == nil && model.panel != nil)
            #expect(model.clippings.items.contains(item))
        }
    }

    @Test func revealVerifiedEntryAndRespectRemoval() async throws {
        try await PDFPanelFixture.run { model, entry, item in
            try await ClippingDestination.reveal(item, in: model)
            #expect(model.panel == nil && model.clippingTarget?.revision == ReadingRevision(entry))
            model.panel = .clippings(nil)
            try model.clippings.remove(item.id)
            #expect(throws: Problem.self) { try ClippingDestination.current(item, in: model) }
        }
    }

    @Test func lateResultsCannotRepopulateAfterClosingOrChangingMount() async throws {
        try await PDFPanelFixture.run { model, entry, item in
            let session = PDFOriginalSession()
            session.start(model, id: item.id)
            session.clear()
            await Task.yield()
            #expect(session.image == nil && session.stamp == nil && !session.busy)
            session.start(model, id: item.id)
            let mount = try #require(model.shelves.first(where: { $0.id == entry.id.library })?.mount)
            try model.toggleWrite(mount)
            try await PDFPanelFixture.settle(session, model)
            #expect(session.failed && session.image == nil)
            session.start(model, id: item.id)
            try await PDFPanelFixture.settle(session, model)
            #expect(session.image != nil && session.stamp?.revision.mode == .readOnly)
            model.panel = .advancedSearch
            session.invalidateIfNeeded(PDFOriginalStamp.capture(model, id: item.id)?.0)
            #expect(session.image == nil && session.failed)
            #expect(model.clippings.items == [item])
        }
    }

    @Test func absentClipAndExternalChangeAreNotPreviewed() async throws {
        try await PDFPanelFixture.run { model, entry, item in
            let session = PDFOriginalSession()
            session.start(model, id: UUID())
            #expect(session.failed && session.image == nil)
            session.start(model, id: item.id)
            model.markdownNotice("原件已更新", id: entry.id.library)
            try await PDFPanelFixture.settle(session, model)
            #expect(session.failed && session.image == nil)
            model.markdownNotice(nil, id: entry.id.library)
            session.start(model, id: item.id)
            try model.clippings.remove(item.id)
            try await PDFPanelFixture.settle(session, model)
            #expect(session.failed && session.image == nil)
        }
    }

    @Test func editingNotesOnReadOnlySourcePersistsLocallyAndRechecksOnReopen() async throws {
        try await PDFPanelFixture.run { model, entry, item in
            let session = PDFOriginalSession()
            let mount = try #require(model.shelves.first(where: { $0.id == entry.id.library })?.mount)
            try model.toggleWrite(mount)
            try await PDFPanelFixture.settle(session, model)
            session.start(model, id: item.id)
            try await PDFPanelFixture.settle(session, model)
            try #require(session.image != nil && session.stamp?.revision.mode == .readOnly)
            let next = "仅本机保存的第二版"
            try model.clippings.updateNote(next, replacing: item)
            session.invalidateIfNeeded(PDFOriginalStamp.capture(model, id: item.id)?.0)
            #expect(session.image != nil)
            let file = model.files.home.appending(path: ClippingPolicy.fileName)
            let opened = ClippingStore(file: file)
            let saved = try #require(opened.items.first)
            #expect(saved.note == next && saved.quote == item.quote && saved.pdfAnchor == item.pdfAnchor)
            let disk = try LibraryStore.load(at: entry.library.root)
            #expect(disk.revision == entry.library.revision)
            session.clear()
            session.start(model, id: saved.id)
            try await PDFPanelFixture.settle(session, model)
            #expect(session.image != nil && !session.failed)
        }
    }

    @Test func staleEditorCannotUndoAnotherSaveOrRecreateDeletedClip() async throws {
        try await PDFPanelFixture.run { model, _, item in
            let file = model.files.home.appending(path: ClippingPolicy.fileName)
            let other = ClippingStore(file: file)
            let store = model.clippings
            try store.updateNote("已修改", replacing: item)
            let before = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try store.updateNote("旧窗口", replacing: item) }
            #expect(throws: Problem.self) { try other.updateNote("旧实例", replacing: item) }
            #expect(try Data(contentsOf: file) == before)
            let saved = try #require(store.items.first)
            try store.remove(item.id)
            #expect(throws: Problem.self) { try store.updateNote("已移除", replacing: saved) }
            #expect(ClippingStore(file: file).items.isEmpty)
        }
    }

    @Test func matchesBothWindowSizesAndAppearances() async throws {
        try await PDFPanelFixture.run { model, entry, item in
            for scheme in [ColorScheme.light, .dark] {
                for size in [CGSize(width: PDFOriginalUI.minimumWidth, height: PDFOriginalUI.minimumHeight),
                             CGSize(width: PDFOriginalUI.width, height: PDFOriginalUI.height)] {
                    let session = PDFOriginalSession()
                    session.start(model, id: item.id)
                    try await PDFPanelFixture.settle(session, model)
                    try #require(session.image != nil)
                    let panel = PDFOriginalSheet(model: model, id: item.id, session: session)
                    let host = NSHostingView(rootView: panel.environment(\.colorScheme, scheme)
                        .frame(width: size.width, height: size.height))
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize == size)
                }
            }
            let disk = try LibraryStore.load(at: entry.library.root)
            #expect(disk.revision == entry.library.revision && model.clippings.items == [item])
        }
    }
}
