import SwiftUI

struct PlanProgressFields: View {
    @Binding var summary: String
    @Binding var next: String
    @Binding var includeTime: Bool
    @Binding var start: Date
    @Binding var end: Date
    let editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: UI.sectionSpacing) {
            textSection(
                title: UI.summaryTitle,
                prompt: UI.summaryPrompt,
                text: $summary
            )
            textSection(
                title: UI.nextTitle,
                prompt: UI.nextPrompt,
                text: $next
            )
            if !editing {
                timeSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func textSection(
        title: String,
        prompt: String,
        text: Binding<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: UI.fieldSpacing) {
            Text(title)
                .font(.subheadline.weight(.medium))
            TextField(title, text: text, prompt: Text(prompt), axis: .vertical)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .lineLimit(UI.lineLimit)
        }
    }

    private var timeSection: some View {
        VStack(alignment: .leading, spacing: UI.timeSpacing) {
            Toggle(UI.includeTimeTitle, isOn: $includeTime)
                .toggleStyle(.checkbox)

            if includeTime {
                VStack(alignment: .leading, spacing: UI.fieldSpacing) {
                    DatePicker(
                        UI.startTitle,
                        selection: $start,
                        in: PlanPolicy.earliest...PlanPolicy.latest,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    DatePicker(
                        UI.endTitle,
                        selection: $end,
                        in: PlanPolicy.earliest...PlanPolicy.latest,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                }
            } else {
                Text(UI.textOnlyNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private enum UI {
        static let sectionSpacing: CGFloat = 12
        static let fieldSpacing: CGFloat = 6
        static let timeSpacing: CGFloat = 8
        static let lineLimit = 1...3

        static let summaryTitle = "本次完成"
        static let summaryPrompt = "记录这次完成了什么"
        static let nextTitle = "下一步"
        static let nextPrompt = "记录下一步计划"
        static let includeTimeTitle = "同时补录实际用时"
        static let textOnlyNote = "只保存文字，不会增加实际用时。"
        static let startTitle = "开始"
        static let endTitle = "结束"
    }
}
