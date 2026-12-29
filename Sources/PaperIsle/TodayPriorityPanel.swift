import SwiftUI
import IsleCore
import OSLog

private enum PriorityUI {
    static let title = "今日重点", symbol = "scope", pin = "pin.fill", more = "其他重点"
    static let pinToday = "置顶到今日重点", remove = "取消今日置顶"
    static let ignore = "今日忽略", restore = "恢复今日推荐"
    static let unavailable = "今日重点暂不可用，请核对计划与同步状态。"
    static let height: CGFloat = 42, minimum: CGFloat = 194, overflowWidth: CGFloat = 42
    static let first = 1
    static func remaining(_ count: Int) -> String { "+\(count)" }
}

private struct PriorityRevision: Equatable, Sendable {
    let version: UUID
    let values: ActionPreferences.Values
    let date: Date
    let enabled: Bool
    let pending: Bool
    let zone = TimeZone.current

    @MainActor func context(_ store: PlanStore) -> TodayPriorityList.Context {
        .init(items: store.items, catalog: enabled ? store.catalog : nil, preferences: store.preferences,
              dependencies: store.dependencies, pending: pending)
    }

    @MainActor func check(_ model: Workspace, _ store: PlanStore, item: PlanItem) throws {
        guard zone == .current, PlanPolicy.calendar.isDateInToday(date), model.omniEnabled == enabled,
              !model.inProgress, !model.omniWrites.busy, model.planner.actions.values == values,
              item.origin != .omniFocus || (enabled && !pending && !model.omniRefresh.requiresRefresh),
              store.generation == version, store.items.contains(item) else { throw PlanArchivePolicy.stale }
        try store.checkRevision(version)
    }
}

/// Menus in the filtered rows and the recommendation strip share one local
/// daily choice. Eligibility is rechecked off the main thread before pinning.
struct TodayPriorityCommands: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let row: OmniTodayIndex.Row
    let date: Date
    let enabled: Bool
    let pending: Bool

    var body: some View {
        let prefs = model.planner.actions
        let revision = PriorityRevision(version: store.generation, values: prefs.values,
                                        date: date, enabled: enabled, pending: pending)
        if prefs.values.rules.recommend, prefs.problem == nil, store.issue == nil,
           revision.context(store).usable(row) {
            let current = prefs.values.current(on: date)
            let pinned = current && prefs.values.focus.contains(row.item.reviewIdentity)
            let ignored = current && prefs.values.ignored.contains(row.item.reviewIdentity)
            Button(pinned ? PriorityUI.remove : PriorityUI.pinToday) {
                choose(pinned ? .remove : .focus, revision)
            }
            Button(ignored ? PriorityUI.restore : PriorityUI.ignore) {
                choose(ignored ? .remove : .ignore, revision)
            }
        }
    }

    private func choose(_ choice: ActionPreferences.Values.Selection, _ revision: PriorityRevision) {
        let context = revision.context(store), selected = row
        Task { @MainActor in
            do {
                try revision.check(model, store, item: selected.item)
                let updated = try await Task.detached(priority: .userInitiated) {
                    try TodayPriorityList.choosing(choice, row: selected, context: context,
                                                   values: revision.values, now: .now)
                }.value
                try revision.check(model, store, item: selected.item)
                try model.planner.actions.save(updated)
            } catch {
                PlanArchivePolicy.log.notice("Rejected a stale or unavailable daily priority choice")
                model.notify(error.localizedDescription)
            }
        }
    }
}

struct TodayPriorityPanel: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let page: OmniTodayIndex.Page
    let date: Date
    let enabled: Bool
    let pending: Bool
    let resume: (PlanItem) -> Void
    @UIState private var loaded: PriorityRevision?
    @UIState private var picks = [TodayPriorityList.Pick]()
    @UIState private var failed = false

    private var revision: PriorityRevision {
        .init(version: store.generation, values: model.planner.actions.values,
              date: date, enabled: enabled, pending: pending)
    }

    var body: some View {
        let request = revision
        if request.values.rules.recommend, store.issue == nil, !page.unavailable {
            VStack(alignment: .leading, spacing: .zero) {
                if let problem = model.planner.actions.problem {
                    Text(problem).foregroundStyle(.red)
                } else if loaded == request {
                    if failed {
                        Text(PriorityUI.unavailable).font(.caption).foregroundStyle(Ink.secondary)
                    } else if !picks.isEmpty {
                        HStack(spacing: MistLayout.interval) {
                            Label(PriorityUI.title, systemImage: PriorityUI.symbol).font(.headline).fixedSize()
                            GeometryReader { size in
                                strip(size.size.width, request: request)
                            }
                        }
                        .frame(height: PriorityUI.height)
                        .padding(.bottom, MistLayout.interval)
                    }
                }
            }
            .padding(.horizontal, PlannerLayout.margin)
            .task(id: request) { await load(request) }
        }
    }

    private func strip(_ width: CGFloat, request: PriorityRevision) -> some View {
        let full = CGFloat(picks.count) * PriorityUI.minimum
        let room = width.isFinite && width < full ? max(.zero, width - PriorityUI.overflowWidth) : full
        let count = min(picks.count, max(PriorityUI.first, Int(room / PriorityUI.minimum)))
        return HStack(spacing: MistLayout.gap) {
            ForEach(picks.prefix(count)) { pick in
                tile(pick, request: request)
            }
            if picks.count > count {
                Menu {
                    ForEach(picks.dropFirst(count)) { pick in
                        Button { open(pick, request) } label: {
                            Text(verbatim: pick.row.item.title + OmniTodayUI.separator + pick.rank.reason)
                        }
                    }
                } label: { Text(PriorityUI.remaining(picks.count - count)) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(PriorityUI.more)
            }
        }
    }

    private func tile(_ pick: TodayPriorityList.Pick, request: PriorityRevision) -> some View {
        let item = pick.row.item
        let action = ProgressEntryUI.label(item)
        let subtitle = [pick.rank.reason, ProgressEntryUI.hint(item)].compactMap { $0 }
            .joined(separator: OmniTodayUI.separator)
        return HStack(spacing: MistLayout.gap) {
            Button { open(pick, request) } label: {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    HStack(spacing: MistLayout.verticalInset) {
                        if pick.pinned { Image(systemName: PriorityUI.pin).font(.caption).foregroundStyle(Ink.accent) }
                        Text(verbatim: item.title).font(.callout.weight(.medium))
                    }
                    Text(verbatim: subtitle).font(.caption).foregroundStyle(Ink.secondary)
                }
                .lineLimit(OmniTodayUI.line)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help([action, item.title, subtitle].joined(separator: OmniTodayUI.separator))
            Menu {
                Button(action) { open(pick, request) }
                TodayPriorityCommands(model: model, store: store, row: pick.row, date: date,
                                      enabled: enabled, pending: pending)
            } label: { Image(systemName: OmniTodayUI.more) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(OmniTodayUI.actions)
        }
        .padding(.horizontal, MistLayout.interval)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pick.pinned ? Ink.selected : Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func open(_ pick: TodayPriorityList.Pick, _ request: PriorityRevision) {
        do {
            try request.check(model, store, item: pick.row.item)
            guard page.nextRefresh > .now else { throw PlanArchivePolicy.stale }
            resume(pick.row.item)
        } catch { model.notify(error.localizedDescription) }
    }

    private func load(_ request: PriorityRevision) async {
        let context = request.context(store), rows = page
        while !Task.isCancelled, request == revision, rows.nextRefresh > .now {
            let worker = Task.detached(priority: .userInitiated) {
                try TodayPriorityList(page: rows, context: context, values: request.values, now: .now)
            }
            do {
                let list = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                 onCancel: { worker.cancel() })
                guard !Task.isCancelled, request == revision else { return }
                picks = list.picks
                failed = false
                loaded = request
            } catch {
                guard !Task.isCancelled, request == revision, rows.nextRefresh > .now else { return }
                PlanArchivePolicy.log.warning("Withheld personal priorities because the snapshot failed validation")
                failed = true
                loaded = request
            }
            do { try await Task.sleep(for: .seconds(ActionRules.Limits.tick)) } catch { return }
        }
    }
}
