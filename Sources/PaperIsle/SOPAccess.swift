import Foundation
import IsleCore

/// Capture only immutable authority for the automation lane. The in-memory
/// permit cannot observe another process revoking a mount or the extension.
struct SOPAccess: Sendable {
    private let stamp: MaterialReviewStamp
    private let files: WorkspaceFiles

    @MainActor init(_ model: Workspace, customer: OmniCustomerScope?) {
        stamp = MaterialReviewStamp(model, customer: customer)
        files = model.files
    }

    func check() throws {
        guard stamp.enabled else { throw ExtensionPreferences.unavailable }
        try stamp.checkAccess(files)
    }

    @MainActor func monitor() async throws {
        try await stamp.monitorAccess(files)
    }
}
