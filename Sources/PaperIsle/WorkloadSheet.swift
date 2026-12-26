import SwiftUI
import IsleCore
import OSLog

struct WorkloadSheet: View {
    private typealias UI = WorkloadUI
    private typealias Risk = WorkloadAnalysis.Risk

    private struct Request: Equatable, Sendable {
        let id: UUID
        let settings: PlanCapacitySettings
        let clock: UUID
        let calendarEnabled: Bool
        let calendarReadable: Bool
        let zone: TimeZone
    }
    private struct Result: Sendable {
        let input: Request
        let scope: WorkloadScope
        let page: WorkloadAnalysis
        let calendarStatus: CalendarBusyFeed.Status
    }

    @ObservedObject var store: PlanStore
    let input: WorkloadInput
    let size: CGSize
    let edit: (PlanItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var settings: PlanCapacitySettings
    @UIState private var selection = WorkloadSelection()
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var clock = UUID()
    @UIState private var rendered: Result?
    @UIState private var error: (request: Request, message: String)?
    @UIState private var stale = false
    @UIState private var information = false
    @UIState private var clearedDay = false

    init(store: PlanStore, input: WorkloadInput, size: CGSize, edit: @escaping (PlanItem) -> Void) {
        self.store = store
        self.input = input
        self.size = size
        self.edit = edit
        _settings = SwiftUI.State(initialValue: input.initialCapacity)
    }

    private var request: Request {
        Request(id: input.id, settings: settings, clock: clock, calendarEnabled: includeCalendar,
                calendarReadable: includeCalendar && CalendarBusyFeed.readable, zone: .current)
    }
    private var invalid: Bool { stale || store.issue != nil || store.generation != input.version }
    private var compact: Bool { size.height < UI.compactHeight }

    var body: some View {
        let key = request
        let value = !invalid && rendered?.input == key ? rendered : nil
        VStack(spacing: .zero) {
            header(value?.scope.label)
            if let warning = value?.calendarStatus.warning {
                Label(warning, systemImage: CalendarBusyFeed.warningIcon)
                    .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            }
            Divider()
            Group {
                if invalid {
                    VStack {
                        BlankState(symbol: UI.warning, title: UI.stale, detail: store.issue ?? UI.changed)
                        Button(OmniSyncUI.reload) {
                            store.reload()
                            if store.issue == nil { dismiss() }
                        }
                    }
                } else if let error, error.request == key {
                    BlankState(symbol: UI.warning, title: UI.failed, detail: error.message)
                } else {
                    VStack(spacing: .zero) {
                        controls(value?.page)
                        if let value {
                            WorkloadChart(page: value.page, compact: compact, selection: $selection)
                                .padding(.horizontal, PlannerLayout.margin)
                                .padding(.bottom, MistLayout.gap)
                            Divider()
                            WorkloadList(page: value.page, selection: $selection, clearedDay: $clearedDay) { row in
                                open(row, in: value)
                            }
                        } else {
                            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .task(id: key) { await load(key) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: min(size.width, UI.maxWidth), height: min(size.height, UI.maxHeight))
        .background(Ink.sheet).foregroundStyle(Ink.primary)
        .onReceive(CalendarBusyFeed.changes) { _ in if CalendarBusyFeed.enabled { clock = UUID() } }
        .task(id: input.version) {
            do { try await store.monitorRevision(input.version) }
            catch {
                guard !Task.isCancelled else { return }
                expire()
            }
        }
        .task(id: input.id) {
            guard input.watchesLinks else { return }
            do { try await store.taskLinks.monitorRevision() }
            catch {
                guard !Task.isCancelled else { return }
                expire()
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clock = UUID() }
    }

    private func header(_ scope: String?) -> some View {
        HStack(spacing: PlannerLayout.gap) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(UI.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let scope {
                    Text(verbatim: scope).font(.callout).foregroundStyle(Ink.secondary)
                        .lineLimit(UI.oneLine).truncationMode(.middle).help(scope)
                }
            }
            Spacer()
            Button { information.toggle() } label: { Label(UI.info, systemImage: UI.details) }
                .buttonStyle(.plain).foregroundStyle(Ink.accent)
                .popover(isPresented: $information) { guide }
            Button(UI.close) { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, PlannerLayout.margin)
        .frame(height: PlannerLayout.topHeight)
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.info).font(.headline)
            Text(UI.scopeHelp)
            Divider()
            ForEach(Risk.allCases, id: \.self) { risk in
                HStack(alignment: .top, spacing: MistLayout.interval) {
                    Text(risk.rawValue).bold().fixedSize()
                    Text(risk.explanation).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            Text(UI.countsHelp + UI.listHelp).foregroundStyle(Ink.secondary)
        }
        .font(.callout).frame(width: UI.infoWidth).padding(PlannerLayout.margin)
        .background(Ink.sheet).foregroundStyle(Ink.primary)
    }

    private func controls(_ page: WorkloadAnalysis?) -> some View {
        HStack(spacing: PlannerLayout.gap) {
            Text(UI.horizon).font(.headline)
            if let page {
                Text(UI.chartSummary(page)).monospacedDigit().foregroundStyle(Ink.secondary)
            }
            Spacer()
            Text(UI.chartAction).font(.callout).foregroundStyle(Ink.secondary).help(UI.chartHelp)
            Picker("口径", selection: $settings.mode) {
                ForEach(PlanCapacitySettings.Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if settings.mode == .hours {
                Stepper(value: $settings.dailyWorkMinutes, in: PlanCapacitySettings.workMinutesRange, step: 30) {
                    Text(UI.hoursLimit(settings.dailyWorkMinutes)).monospacedDigit()
                }
                .fixedSize().accessibilityLabel(UI.capacity).help(UI.capacityHelp)
            } else {
                Stepper(value: $settings.dailyCountLimit, in: WorkloadPolicy.capacityRange) {
                    Text(UI.limit(settings.dailyCountLimit)).monospacedDigit()
                }
                .fixedSize().accessibilityLabel(UI.capacity).help(UI.capacityHelp)
            }
        }
        .padding(.horizontal, PlannerLayout.margin)
        .padding(.top, MistLayout.interval)
        .padding(.bottom, MistLayout.verticalInset)
    }

    private func expire() {
        stale = true
        information = false
        rendered = nil
        PlanArchivePolicy.log.warning("Stopped showing an outdated workload")
    }

    private func open(_ row: WorkloadAnalysis.Row, in result: Result) {
        guard !invalid, request == result.input, rendered?.page.id == result.page.id else { return }
        let now = Date.now
        guard result.page.measured <= now, now < result.page.nextRefresh else { clock = UUID(); return }
        do {
            edit(try input.open(row, from: result.page, in: store, now: now))
        } catch { expire() }
    }

    private func load(_ key: Request) async {
        let cached = rendered.flatMap { result in
            result.input.id == key.id && result.input.zone == key.zone ? result.scope : nil
        }
        let job = Task.detached(priority: .userInitiated) { [input] in
            let scope = try cached ?? input.scope()
            let now = Date.now
            let calendar = PlanPolicy.calendar
            let start = calendar.startOfDay(for: now)
            guard let end = calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: start) else {
                throw PlanPolicy.invalid
            }
            let feed = key.calendarEnabled ? CalendarBusyFeed.query(DateInterval(start: start, end: end))
                                           : .init(status: .off)
            let page = try WorkloadAnalysis(scope: scope, now: now, settings: key.settings, busy: feed.spans)
            return Result(input: key, scope: scope, page: page, calendarStatus: feed.status)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                               onCancel: { job.cancel() })
            guard !Task.isCancelled, !invalid, key == request else { return }
            guard result.page.nextRefresh > .now else { clock = UUID(); return }
            let previous = selection.day
            selection.reconcile(result.page)
            if selection.day != previous { clearedDay = true }
            if rendered == nil, result.page.atRisk == .zero { selection.category = .all }
            rendered = result
            error = nil
            try await Task.sleep(for: .seconds(max(OmniTodayUI.minRefresh, result.page.nextRefresh.timeIntervalSinceNow)))
            if !Task.isCancelled, request == key { clock = UUID() }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, key == request else { return }
            self.error = (key, error.localizedDescription)
            PlanArchivePolicy.log.warning("Could not prepare workload analysis")
        }
    }
}
