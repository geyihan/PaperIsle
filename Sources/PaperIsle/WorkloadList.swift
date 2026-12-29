import SwiftUI
import IsleCore

struct WorkloadList: View {
    private typealias UI = WorkloadUI
    private typealias Category = WorkloadSelection.Category
    private typealias Risk = WorkloadAnalysis.Risk
    private typealias Row = WorkloadAnalysis.Row
    private struct Search: Equatable, Sendable {
        let snapshot: UUID
        let selection: WorkloadSelection
    }
    private struct Matches: Sendable {
        let request: Search
        let count: Int
        let sections: [WorkloadAnalysis.Section]
    }

    let page: WorkloadAnalysis
    @Binding var selection: WorkloadSelection
    @Binding var clearedDay: Bool
    let edit: (WorkloadAnalysis.Row) -> Void
    @UIState private var rendered: Matches?
    @UIState private var failure: (request: Search, message: String)?

    private var request: Search { Search(snapshot: page.id, selection: selection) }
    private var filtered: Bool {
        selection.category != .all || selection.day != nil || !selection.query.isEmpty
    }

    var body: some View {
        let input = request
        let matches = rendered?.request == input ? rendered : nil
        HStack(spacing: .zero) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                search(matches?.count)
                if clearedDay { Text(UI.expiredDay).font(.callout).foregroundStyle(Ink.secondary) }
                if let failure, failure.request == input {
                    Text(failure.message).foregroundStyle(.red)
                    Spacer()
                } else if let matches {
                    if matches.sections.isEmpty {
                        empty
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: .zero) {
                                ForEach(matches.sections) { section in
                                    PlannerTaskRows(section.rows, hierarchy: page.hierarchy, item: \.task.item) { task in
                                        line(task, input: input)
                                        Divider()
                                    }
                                }
                            }
                        }
                        .id(input.selection)
                    }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.top, MistLayout.interval).padding(.horizontal, PlannerLayout.gap)
        }
        .onChange(of: selection) { _, _ in clearedDay = false }
        .task(id: input) { await load(input) }
    }

    private var sidebar: some View {
        VStack(spacing: MistLayout.compact) {
            filter(.all, UI.all, icon: UI.allIcon, count: page.rows.count, hint: UI.listHelp)
            filter(.flagged, UI.flagged, icon: UI.flaggedIcon, count: page.atRisk, hint: UI.countsHelp)
            Divider().padding(.vertical, MistLayout.verticalInset)
            ForEach(Risk.allCases, id: \.self) { risk in
                filter(.risk(risk), risk.rawValue, icon: risk.symbol,
                       count: page.counts[risk, default: .zero], hint: risk.explanation)
            }
            Spacer(minLength: .zero)
        }
        .padding(MistLayout.interval)
        .frame(width: UI.sidebar)
        .background(Ink.sidebar)
    }

    private func filter(_ category: Category, _ title: String, icon: String, count: Int, hint: String) -> some View {
        let active = category == selection.category
        return Button { selection.category = category } label: {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: icon).frame(width: PlannerLayout.margin)
                Text(title)
                Spacer(minLength: .zero)
                Text(count.formatted()).font(.callout.monospacedDigit())
            }
            .lineLimit(UI.oneLine).minimumScaleFactor(UI.minScale)
            .fontWeight(active ? .semibold : .regular)
            .foregroundStyle(active ? Ink.accent : Ink.primary)
            .padding(.horizontal, MistLayout.gap).frame(height: UI.filterHeight)
            .background(active ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(UI.number(count))
        .accessibilityAddTraits(active ? .isSelected : []).help(hint)
    }

    private func search(_ count: Int?) -> some View {
        HStack(spacing: MistLayout.interval) {
            if let day = selection.day {
                Picker(WorkloadListUI.basis, selection: $selection.basis) {
                    ForEach(WorkloadAnalysis.Basis.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Button { selection.day = nil } label: {
                    Label(day.formatted(Desktop.dateFormat), systemImage: WorkloadListUI.clear)
                }
                .accessibilityLabel(UI.clearDay).help(UI.clearDay).fixedSize()
            }
            PlanChoiceSearch(text: $selection.query, prompt: UI.search)
            if let count {
                Text(UI.number(count)).foregroundStyle(Ink.secondary).monospacedDigit().fixedSize()
            }
            Button(UI.reset) { selection = WorkloadSelection(category: .all) }
                .buttonStyle(.plain).foregroundStyle(Ink.accent).disabled(!filtered).fixedSize()
        }
    }

    private var empty: some View {
        VStack(spacing: MistLayout.interval) {
            if page.rows.isEmpty {
                Text(UI.empty).font(.headline)
                Text(UI.emptyHint)
            } else {
                Text(page.atRisk == .zero && selection.category == .flagged ? UI.noRisk : UI.noMatch)
                Button(UI.showAll) { selection = WorkloadSelection(category: .all) }
            }
        }
        .foregroundStyle(Ink.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func line(_ row: Row, input: Search) -> some View {
        let item = row.task.item
        let subtitle = [item.origin.label, item.extra ? PlanReport.Format.temporary : nil, row.task.path]
            .compactMap { $0 }.joined(separator: UI.separator)
        let timing = [row.task.schedule.map { UI.planned + PlanReport.Format.space + $0.fullLabel } ?? UI.unscheduled,
                      item.due.map { UI.due + PlanReport.Format.space + $0.formatted(OmniTodayUI.dateTime.year()) }]
            .compactMap { $0 }.joined(separator: UI.separator)
        let reasons = row.risks.map { $0 == .repeated ? UI.moves(row.moves) : $0.rawValue }
        let hint = [item.title, subtitle, timing, reasons.joined(separator: UI.separator), UI.open]
            .filter { !$0.isEmpty }.joined(separator: PlanReport.Format.newline)
        return Button {
            guard input == request, rendered?.request == input else { return }
            edit(row)
        } label: {
            HStack(spacing: MistLayout.interval) {
                VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                    Text(verbatim: item.title).font(.body.weight(.medium))
                    Text(verbatim: subtitle).font(.caption).foregroundStyle(Ink.secondary)
                }
                .truncationMode(.middle)
                Spacer(minLength: .zero)
                VStack(alignment: .trailing, spacing: MistLayout.verticalInset) {
                    HStack(spacing: MistLayout.verticalInset) {
                        ForEach(row.risks, id: \.self) { risk in
                            Text(risk == .repeated ? UI.moves(row.moves) : risk.rawValue)
                                .font(.caption.weight(.medium)).foregroundStyle(risk.tint)
                                .padding(.horizontal, UI.badgeInset).padding(.vertical, MistLayout.compact)
                                .background(risk.tint.opacity(UI.badgeTint), in: RoundedRectangle(cornerRadius: UI.barRadius))
                        }
                    }
                    Text(verbatim: timing).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
                .layoutPriority(WorkloadListUI.timingPriority)
                Image(systemName: WorkloadListUI.open).font(.caption).foregroundStyle(Ink.secondary)
            }
            .lineLimit(UI.oneLine).frame(height: UI.rowHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(hint).accessibilityLabel(item.title).accessibilityValue(hint)
    }

    private func load(_ input: Search) async {
        let job = Task.detached(priority: .userInitiated) { [page] in
            guard PlanChoiceLayout.valid(input.selection.query) else { throw Problem(PlanChoiceLayout.invalidSearch) }
            if !input.selection.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            let rows = try input.selection.results(in: page)
            return Matches(request: input, count: rows.count, sections: page.sections(for: rows))
        }
        do {
            let matches = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                onCancel: { job.cancel() })
            guard !Task.isCancelled, request == input else { return }
            failure = nil
            rendered = matches
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, request == input else { return }
            failure = (input, error.localizedDescription)
        }
    }
}

private enum WorkloadListUI {
    static let basis = "日期口径"
    static let clear = "xmark.circle.fill", open = "chevron.right"
    static let timingPriority: Double = 1
}
