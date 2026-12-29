import SwiftUI

struct WeekReflectionProgressList: View {
    private enum Constants {
        static let headerPrefix = "本周进展 · "
        static let headerSuffix = " 项"
        static let localOnlyHint = "仅本机查看"
        static let entryCountSuffix = " 条"
        static let expandedSymbol = "chevron.down"
        static let collapsedSymbol = "chevron.right"
        static let expandedAccessibilityValue = "已展开"
        static let collapsedAccessibilityValue = "已折叠"

        static let dateFormat = Date.FormatStyle(date: .abbreviated, time: .shortened)

        static let headerFont: Font = .headline
        static let groupTitleFont: Font = .body.weight(.medium)
        static let entryDateFont: Font = .caption.weight(.medium)
        static let metaFont: Font = .caption
        static let bodyFont: Font = .callout
        static let chevronFont: Font = .caption.weight(.semibold)

        static let chevronWidth: CGFloat = 12
        static let headerItemSpacing: CGFloat = 8
        static let entryLeadingIndent: CGFloat = chevronWidth + headerItemSpacing
        static let groupHeaderVerticalPadding: CGFloat = 4
        static let entryVerticalPadding: CGFloat = 4
        static let detailSpacing: CGFloat = 4
        static let fieldSpacing: CGFloat = 2

        static func headerTitle(for count: Int) -> String {
            "\(headerPrefix)\(count)\(headerSuffix)"
        }

        static func entryCountLabel(for count: Int) -> String {
            "\(count)\(entryCountSuffix)"
        }
    }

    let groups: [WeekReflectionProgress]
    @UIState private var expandedGroupIDs: Set<UUID> = []

    var body: some View {
        if !groups.isEmpty {
            let lastGroupID = groups.last?.id

            LazyVStack(alignment: .leading, spacing: WeekPlanStyle.gap) {
                headerRow(totalCount: groups.count)

                ForEach(groups) { group in
                    groupRows(group, isLast: group.id == lastGroupID)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(WeekPlanStyle.dayInset)
        }
    }

    private func headerRow(totalCount: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: WeekPlanStyle.gap) {
            Text(verbatim: Constants.headerTitle(for: totalCount))
                .font(Constants.headerFont)
                .foregroundStyle(Ink.primary)

            Spacer(minLength: Constants.headerItemSpacing)

            Text(verbatim: Constants.localOnlyHint)
                .font(Constants.metaFont)
                .foregroundStyle(Ink.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func groupRows(_ group: WeekReflectionProgress, isLast: Bool) -> some View {
        let isExpanded = expandedGroupIDs.contains(group.id)

        groupHeader(group, isExpanded: isExpanded)

        if isExpanded {
            ForEach(group.entries) { entry in
                entryRow(entry)
            }
        }

        if !isLast {
            Divider()
        }
    }

    private func groupHeader(_ group: WeekReflectionProgress, isExpanded: Bool) -> some View {
        Button {
            toggleGroup(group.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Constants.headerItemSpacing) {
                Image(systemName: isExpanded ? Constants.expandedSymbol : Constants.collapsedSymbol)
                    .font(Constants.chevronFont)
                    .foregroundStyle(Ink.secondary)
                    .frame(width: Constants.chevronWidth, alignment: .leading)

                Text(verbatim: group.title)
                    .font(Constants.groupTitleFont)
                    .foregroundStyle(Ink.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(verbatim: Constants.entryCountLabel(for: group.entries.count))
                    .font(Constants.metaFont)
                    .foregroundStyle(Ink.secondary)
                    .fixedSize()
            }
            .padding(.vertical, Constants.groupHeaderVerticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(
            Text(verbatim: isExpanded ? Constants.expandedAccessibilityValue : Constants.collapsedAccessibilityValue)
        )
    }

    private func entryRow(_ entry: WeekReflectionProgress.Entry) -> some View {
        VStack(alignment: .leading, spacing: Constants.detailSpacing) {
            Text(verbatim: entry.date.formatted(Constants.dateFormat))
                .font(Constants.entryDateFont)
                .foregroundStyle(Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !entry.summary.isEmpty {
                detailField(label: entry.reviewLabel ?? PlanProgressPolicy.summary, content: entry.summary)
            }

            if !entry.next.isEmpty {
                detailField(label: entry.reviewLabel ?? PlanProgressPolicy.next, content: entry.next)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, Constants.entryLeadingIndent)
        .padding(.vertical, Constants.entryVerticalPadding)
    }

    private func detailField(label: String, content: String) -> some View {
        VStack(alignment: .leading, spacing: Constants.fieldSpacing) {
            Text(verbatim: label)
                .font(Constants.metaFont)
                .foregroundStyle(Ink.secondary)

            Text(verbatim: content)
                .font(Constants.bodyFont)
                .foregroundStyle(Ink.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func toggleGroup(_ id: UUID) {
        if expandedGroupIDs.contains(id) {
            expandedGroupIDs.remove(id)
        } else {
            expandedGroupIDs.insert(id)
        }
    }

}
