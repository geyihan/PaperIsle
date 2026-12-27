import SwiftUI

struct OmniSyncRecoveryView: View {
    private enum UI {
        static let title = "写入核对", result = "中断时的结果", current = "最近同步的副本"
        static let refreshed = "已手动同步。此处保留中断时的结果，当前副本无法证明由哪次操作修改。"
        static let general = "本次操作没有可单独定位的任务。请在原入口核对回执和操作对象。"
        static let waiting = "请在计划中心的「同步核对」中检查等待任务和原任务。"
        static let creation = "请在 OmniFocus 核实是否已创建任务。会议和 SOP 的已知回执仍在原入口单独核对。"
        static let absent = "原执行实例已变化或不可用", missing = "当前失联，显示最后可用的副本"
        static let width: CGFloat = 570, height: CGFloat = 380, stateWidth: CGFloat = 104
    }

    let review: OmniSyncRecovery
    let pending: Bool
    @ObservedObject var store: PlanStore
    @Environment(\.dismiss) private var dismiss

    private var message: String {
        switch review.operation {
        case .creation: UI.creation
        case .waiting: UI.waiting
        default: UI.general
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Text(UI.title + OmniSyncUI.separator + review.operation.title)
                    .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(OmniSyncUI.close) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(pending ? OmniSyncUI.reviewNotice : UI.refreshed)
                .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if review.subjects.isEmpty {
                Text(message).textSelection(.enabled)
                Spacer()
            } else if store.issue == nil, let matches = try? review.matching(store.items) {
                HStack {
                    Text(UI.result).frame(width: UI.stateWidth, alignment: .leading)
                    Text(UI.current)
                }.font(.caption).foregroundStyle(Ink.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: PlannerLayout.gap) {
                        ForEach(review.subjects) { subject in
                            HStack(alignment: .top) {
                                Text(subject.state.label)
                                    .foregroundStyle(subject.state == .unknown ? Color.orange : Ink.secondary)
                                    .frame(width: UI.stateWidth, alignment: .leading)
                                if let item = matches[subject.id] {
                                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                                        Text(verbatim: item.title).fontWeight(.medium)
                                        Text(verbatim: details(item)).font(.callout).foregroundStyle(Ink.secondary)
                                    }.textSelection(.enabled)
                                } else {
                                    Text(UI.absent)
                                }
                            }
                            Divider()
                        }
                    }
                }
            } else {
                Text(OmniSyncRecovery.Policy.unavailable.message)
                Spacer()
            }
        }.padding(OmniSyncUI.headerInset)
            .frame(width: UI.width, height: UI.height)
            .foregroundStyle(Ink.primary).background(Ink.sheet).paperTint()
    }

    private func details(_ item: PlanItem) -> String {
        var fields = [item.project?.fullName ?? OmniSyncUI.inbox]
        if item.missing { fields.append(UI.missing) }
        else {
            fields.append(item.status.label)
            if let id = item.remoteID, let instant = store.catalog?.plannedDates?[id] {
                fields.append(instant.formatted(OmniSyncUI.date.year()))
            } else {
                fields.append(item.remotePlan?.formatted(Desktop.dateFormat.year()) ?? OmniSyncUI.unplanned)
            }
        }
        return fields.joined(separator: OmniSyncUI.separator)
    }
}
