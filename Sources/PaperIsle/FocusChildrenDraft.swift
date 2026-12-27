import AppKit
import Observation
import SwiftUI
import IsleCore
import OSLog

/// Session-only recovery for the user-entered title. Keep no destination or
/// action in the draft. A replacement sheet cannot adopt an earlier request.
@MainActor @Observable
final class FocusChildrenDraft {
    private(set) var owner: UUID?
    private(set) var title = String()
    private(set) var submitting = false
    var hasPendingDraft: Bool { !title.clean.isEmpty }

    func begin(_ request: UUID) throws {
        guard !hasPendingDraft, !submitting else { throw FocusChildrenUI.pending }
        title = String()
        owner = request
    }

    func edit(_ value: String, for request: UUID) throws {
        guard owner == request, !submitting else { throw PlanArchivePolicy.stale }
        try PlanPolicy.checkInput(value, FocusChildrenUI.name, limit: PlanPolicy.maxTitle)
        title = value
    }

    func start(_ request: UUID) throws -> String {
        guard owner == request, !submitting else { throw PlanArchivePolicy.stale }
        let name = try FocusChildrenSnapshot.title(title)
        submitting = true
        return name
    }

    func finish(_ request: UUID, saved: Bool) {
        guard owner == request, submitting else { return }
        submitting = false
        if saved { clear(request) }
        else { PlanArchivePolicy.log.warning("Focus child title retained after unconfirmed submission") }
    }

    func clear(_ request: UUID) {
        guard owner == request, !submitting else { return }
        owner = nil
        title = String()
    }
}

struct FocusChildrenRescue: View {
    private typealias UI = FocusChildrenUI
    let session: FocusSessionState
    @UIState private var discard: UUID?
    @UIState private var message: String?

    var body: some View {
        let draft = session.childDraft
        if draft.hasPendingDraft, let owner = draft.owner {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Text(UI.retained).font(.caption.weight(.semibold))
                Text(verbatim: draft.title).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(UI.copy) {
                        guard draft.owner == owner, draft.hasPendingDraft else { return }
                        let board = NSPasteboard.general
                        board.clearContents()
                        message = board.setString(draft.title, forType: .string) ? UI.copied : UI.copyFailed
                    }
                    Button(UI.discard, role: .destructive) { discard = owner }.disabled(draft.submitting)
                }.controlSize(.small)
                if let message { Text(message).font(.caption).foregroundStyle(Ink.secondary) }
            }
            .confirmationDialog(UI.discardPrompt, isPresented: Binding(get: { discard != nil },
                set: { if !$0 { discard = nil } }), titleVisibility: .visible, presenting: discard) { request in
                Button(UI.discard, role: .destructive) {
                    draft.clear(request)
                    message = nil
                }
                Button(UI.cancel, role: .cancel) {}
            } message: { _ in Text(UI.discardDetail) }
        }
    }
}
