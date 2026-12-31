import Foundation
import Testing
@testable import PaperIsle

@MainActor
struct InlineDraftContextTests {
    @Test func idleContextAllowsAllOperations() {
        let context = InlineDraftContext.idle
        #expect(!context.isActive)
        #expect(context.permits(.browse))
        #expect(context.permits(.create))
        #expect(context.permits(.mutate))
    }

    @Test func activePhasesAllowBrowsingAndBlockWrites() {
        for phase in [InlineDraftContext.Phase.preparing, .editing, .saving] {
            let context = InlineDraftContext(requestID: UUID(), phase: phase,
                                             surface: .quadrants, anchor: UUID())
            #expect(context.isActive)
            #expect(context.allowsBrowsing)
            #expect(context.permits(.browse))
            #expect(!context.permits(.create))
            #expect(!context.permits(.mutate))
        }
    }

    @Test func phaseFlagsRemainSpecific() {
        let preparing = InlineDraftContext(requestID: UUID(), phase: .preparing,
                                           surface: .taskBoard, anchor: nil)
        #expect(preparing.isPreparing)
        #expect(!preparing.isEditing)
        #expect(!preparing.isSaving)

        let saving = InlineDraftContext(requestID: UUID(), phase: .saving,
                                        surface: .calendar, anchor: nil)
        #expect(!saving.isPreparing)
        #expect(!saving.isEditing)
        #expect(saving.isSaving)
    }
}
