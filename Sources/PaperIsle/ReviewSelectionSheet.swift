import Foundation
import IsleCore
import SwiftUI

struct ReviewSelectionSheet: View {
    let candidates: [WeekSchedule.Row]
    let conflicts: Set<UUID>
    let onStage: (Set<UUID>) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @UIState private var selected = Set<UUID>()
    @UIState private var error: String? = nil

    private enum Spec {
        static let title = "下周排期预览"
        static let hint = "仅用于排期预览，不会写入数据"
        static let empty = "暂无可排期任务"
        static let conflict = "下周已超过截止日"
        static let cancel = "取消"
        static let submit = "加入预览"
        static let width: CGFloat = 460
        static let listMinHeight: CGFloat = 220
        static let padding: CGFloat = 16
        static let spacing: CGFloat = 12
        static let rowSpacing: CGFloat = 4
        static let metaSpacing: CGFloat = 8
        static let titleLines = 2
    }

    private var canSubmit: Bool {
        let valid = Set(candidates.map(\.id)).subtracting(conflicts)
        return !selected.isEmpty && selected.isSubset(of: valid)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spec.spacing) {
            Text(Spec.title).font(.headline)
            Text(Spec.hint).font(.caption).foregroundStyle(.secondary)
            if candidates.isEmpty {
                Text(Spec.empty).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: Spec.listMinHeight)
            } else {
                List(candidates) { rowView($0) }.frame(minHeight: Spec.listMinHeight)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(Spec.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(Spec.submit, action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
            }
        }
        .padding(Spec.padding)
        .frame(width: Spec.width)
    }

    private func rowView(_ row: WeekSchedule.Row) -> some View {
        let conflicted = conflicts.contains(row.id)
        return Toggle(isOn: binding(for: row.id, disabled: conflicted)) {
            VStack(alignment: .leading, spacing: Spec.rowSpacing) {
                Text(row.title).lineLimit(Spec.titleLines)
                HStack(spacing: Spec.metaSpacing) {
                    if let project = row.project?.name, !project.isEmpty { Text(project) }
                    Text(PlanReport.Format.date(row.day))
                    if conflicted { Text(Spec.conflict).foregroundStyle(.orange) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .disabled(conflicted)
    }

    private func binding(for id: UUID, disabled: Bool) -> Binding<Bool> {
        Binding(get: { !disabled && selected.contains(id) }, set: { on in
            guard !disabled else { return }
            if on { selected.insert(id) } else { selected.remove(id) }
            error = nil
        })
    }

    private func submit() {
        guard canSubmit else { return }
        error = nil
        do { try onStage(selected); dismiss() } catch { self.error = error.localizedDescription }
    }
}
