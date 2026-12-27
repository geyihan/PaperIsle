import SwiftUI

/// This summary is local and unscoped. No source, customer, task, receipt
/// identifier or progress counts can be shown before a verified resume.
enum SOPRecoveryStatus: Equatable, Sendable {
    case unavailable, clear, unknown, received

    init(_ snapshot: SOPJournal.Snapshot?) {
        guard let snapshot else { self = .unavailable; return }
        guard let pending = snapshot.run?.pending else { self = .clear; return }
        self = pending.receipt == nil ? .unknown : .received
    }

    var message: String {
        switch self {
        case .unavailable: SOPJournal.Policy.unavailable.message
        case .clear: "本机没有待核对的 SOP 创建结果。"
        case .unknown: "尚未取得回执，无法判断任务是否已创建。记录将保留，不会重发。"
        case .received: "已取得回执，尚未核实对应任务。记录将保留，不会重发。"
        }
    }

    static func needsSync(_ pending: SOPRun.Pending, generation: UUID, lastSync: Date?) -> Bool {
        guard generation != pending.version, let lastSync else { return true }
        return lastSync < pending.reservedAt
    }
}

struct SOPRecoverySheet: View {
    enum UI {
        static let title = "SOP 待核对操作…"
        static let heading = "SOP 待核对操作"
        static let sync = "请关闭窗口，在计划中心手动同步后再核对。"
        static let check = "请在原客户范围内核对。原文、项目或访问权限变化时保留记录，无法确认的任务请勿认领。"
    }

    @StateObject private var session: SOPSession

    init(model: Workspace, customer: OmniCustomerScope?, writer: OmniTaskWriter, reader: OmniPlanReader) {
        _session = StateObject(wrappedValue: SOPSession(model: model, customer: customer,
                                                        writer: writer, reader: reader))
    }

    var body: some View {
        SOPPreviewSheet(session: session, recoveryOnly: true)
    }
}
