import Foundation
import SwiftUI
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("独立 SOP 未决状态", .serialized)
struct SOPRecoveryTests {
    @Test(arguments: [true, false])
    func changedDocumentKeepsPendingStatusPrivateAndReadOnly(receipt: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home)
            let journal = host.journal
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let empty = try journal.read()
            #expect(SOPRecoveryStatus(empty) == .clear)
            let ready = try journal.begin(empty, preview: preview, project: SOPFixture.project,
                                          selection: Set(preview.outline.nodes.map(\.id)), model: model)
            #expect(SOPRecoveryStatus(ready) == .clear)
            let reserved = try journal.reserve(ready, preview: preview, model: model)
            if receipt { _ = try journal.record("privateReceipt", for: reserved) }
            let before = try journal.read()
            var changed = entry.doc
            changed.body += "\n- 变更来源"
            _ = try LibraryStore.save(changed, in: entry.library)
            let session = SOPSession(model: model, customer: nil, writer: host.writer("{}"), reader: host.reader())
            session.open()
            defer { session.cancel() }
            let status = SOPRecoveryStatus(session.snapshot)
            #expect(status == (receipt ? SOPRecoveryStatus.received : .unknown))
            for secret in [entry.doc.title, "交付", "privateReceipt", model.files.home.path, SOPFixture.project] {
                #expect(!status.message.contains(secret))
            }
            for mode in [ColorScheme.light, .dark] {
                let sheet = SOPPreviewSheet(session: session, recoveryOnly: true)
                let width = SOPPreviewSheet.UI.compactWidth
                let view = NSHostingView(rootView: sheet.environment(\.colorScheme, mode).frame(width: width))
                view.layoutSubtreeIfNeeded()
                #expect(view.fittingSize.width == width && view.fittingSize.height == SOPPreviewSheet.UI.height)
            }
            let job = try #require(session.start(.resume))
            await job.value
            #expect(session.review == nil && session.problem != nil)
            #expect(SOPRecoveryStatus(session.snapshot) == status)
            #expect(try journal.read() == before)
            #expect(host.history.isEmpty && model.plans.items.isEmpty && model.taskLinks.items.isEmpty)
        }
    }

    @Test func unavailableAndStaleSyncNeverIndicateSuccessfulVerification() {
        #expect(SOPRecoveryStatus(nil) == .unavailable)
        let pending = SOPRun.Pending(token: UUID(), reservedAt: .now, version: UUID(), receipt: nil)
        #expect(SOPRecoveryStatus.needsSync(pending, generation: UUID(), lastSync: nil))
        #expect(SOPRecoveryStatus.needsSync(pending, generation: pending.version, lastSync: .now))
        #expect(SOPRecoveryStatus.needsSync(pending, generation: UUID(), lastSync: .distantPast))
        #expect(!SOPRecoveryStatus.needsSync(pending, generation: UUID(), lastSync: pending.reservedAt))
    }
}
