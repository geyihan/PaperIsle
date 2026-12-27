import Foundation
import IsleCore

/// Only explicit choices enter the report. Neither a folder name nor a
/// calendar title can expand the selection to a different customer.
struct BriefingViewInput: Equatable {
    var customer: OmniCustomerScope?
    var since: Date
    var includeMaterials = false
    var includeNotes = false
    var includeMeeting = false

    static func initialDate(now: Date = .now) -> Date {
        let calendar = PlanPolicy.calendar
        let today = calendar.startOfDay(for: now)
        let previous = calendar.date(byAdding: .day, value: -PlanPolicy.weekDays, to: today)
        return max(PlanPolicy.earliest, min(PlanPolicy.latest, previous ?? today))
    }

    mutating func selectFolder(_ id: String?) {
        guard id != customer?.folderID else { return }
        let sources = customer?.sources ?? .omni
        customer = id.map { OmniCustomerScope(folderID: $0, sources: sources) }
    }

    func validate(meeting: Meeting?, request: MeetingRequest?, now: Date) throws -> OmniCustomerScope {
        guard let customer else { throw OmniFolderIndex.unavailable }
        try customer.validate()
        try PlanPolicy.validateDate(since)
        try PlanPolicy.validateDate(now)
        guard since <= now else { throw PlanPolicy.invalid }
        if includeMeeting {
            guard let meeting, let request else { throw MeetingPolicy.unavailable }
            _ = try request.validated([meeting])
        }
        return customer
    }
}

/// Retiring a request also retires its edition. Changing from A to B and back
/// to A cannot restore an in-flight response or an earlier document preview.
struct BriefingViewState<Content> {
    var input: BriefingViewInput {
        didSet { if oldValue != input { invalidate() } }
    }
    private(set) var ticket: UUID?
    private(set) var result: Content?

    init(input: BriefingViewInput) { self.input = input }

    @discardableResult mutating func start() -> UUID {
        let id = UUID()
        result = nil
        ticket = id
        return id
    }

    @discardableResult mutating func accept(_ value: Content, ticket id: UUID) -> Bool {
        guard ticket == id else { return false }
        result = value
        ticket = nil
        return true
    }

    mutating func invalidate() {
        ticket = nil
        result = nil
    }
}
