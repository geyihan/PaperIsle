import SwiftUI

private enum PlannerToastUI {
    static let editReason = "改原因"
    static let reasonTitle = "修改改期原因"
    static let reasonPlaceholder = "单行原因"
    static let save = "保存"
    static let undo = "撤销"
    static let dismiss = "关闭提示"
}

enum PlannerToastTone {
    case success
    case warning

    var icon: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .success: Ink.completion
        case .warning: .orange
        }
    }
}

/// Shared transient result bar for planner actions. The action surface is
/// deliberately generic so local moves, batch operations and tag changes use
/// the same dismissal and undo affordance.
struct PlannerToast: View {
    let message: String
    var tone: PlannerToastTone = .success
    var canEditReason = false
    var onUndo: (() -> Void)? = nil
    var onUpdateReason: ((String) -> Void)? = nil
    let onDismiss: () -> Void
    @UIState private var editingReason = false
    @UIState private var reasonText = ""

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            Image(systemName: tone.icon).foregroundStyle(tone.tint)
            Text(message).font(.callout).lineLimit(1)
            Spacer(minLength: .zero)
            if canEditReason, let onUpdateReason {
                Button(PlannerToastUI.editReason) { editingReason = true }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .popover(isPresented: $editingReason) {
                        VStack(alignment: .leading, spacing: MistLayout.gap) {
                            Text(PlannerToastUI.reasonTitle).font(.headline)
                            TextField(PlannerToastUI.reasonPlaceholder, text: $reasonText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                            HStack {
                                Spacer()
                                Button(PlannerLayout.cancel) { editingReason = false }
                                Button(PlannerToastUI.save) {
                                    onUpdateReason(reasonText)
                                    editingReason = false
                                }
                                .disabled(reasonText.clean.isEmpty)
                                .mistPrimaryAction()
                            }
                        }
                        .padding(MistLayout.interval)
                    }
            }
            if let onUndo {
                Button(PlannerToastUI.undo, action: onUndo)
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fontWeight(.medium)
            }
            IconButton("xmark", PlannerToastUI.dismiss, action: onDismiss)
        }
        .padding(.horizontal, MistLayout.interval)
        .frame(height: 34)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ControlLayout.radius)
                .strokeBorder(tone.tint.opacity(0.4), lineWidth: MistLayout.separator)
                .allowsHitTesting(false)
        }
    }
}

struct PlannerUndoButton: View {
    let title: String
    let icon: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: icon).fixedSize()
                Image(systemName: icon)
            }
        }
        .accessibilityLabel(title)
        .help(title)
        .disabled(disabled)
    }
}
