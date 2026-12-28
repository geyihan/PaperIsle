import AppKit
import SwiftUI
import OSLog
import IsleCore

struct WeekReflectionView: View {
    private typealias Copy = WeekReflection.Copy
    private typealias Style = WeekPlanStyle
    private enum UI {
        static let width: CGFloat = 680, height: CGFloat = 580, picker: CGFloat = 190
        static let sampleLimit = 5, titleLines = 2
        static let approve = "已核对混合来源，允许复制本次复盘"
        static let refresh = "刷新", done = "完成", copy = "复制复盘"
        static let unavailable = "暂时无法复盘", errorSymbol = "calendar.badge.exclamationmark"
        static let empty = "暂无记录", emptySymbol = "calendar"
        static let timing = "估时与实耗", insights = "下次安排", lens = "复盘视角"
        static let privacy = "本机分析 · 仅复制统计和建议"
        static let copied = "已复制复盘", failed = "复制失败"
        static let lensHint = "仅调整复盘提示，统计范围跟随周计划筛选。"
        static let detail = "按偏差大小显示，最多 \(sampleLimit) 项"
    }

    private struct Query: Equatable, Sendable {
        let generation, refresh: UUID
        let filter: PlanFilter
        let omniEnabled: Bool
        let issue: String?
        let zone = TimeZone.current
    }

    @ObservedObject var store: PlanStore
    let filter: PlanFilter
    let omniEnabled: Bool
    @Environment(\.dismiss) private var dismiss
    @UIState private var refresh = UUID()
    @UIState private var loaded: Query?
    @UIState private var report: WeekReflection?
    @UIState private var problem: String?
    @UIState private var notice: String?
    @UIState private var lens = WeekReflection.Lens.everyday
    @UIState private var consent = CustomerReportConsent()
    @UIState private var previewID = UUID()

    private var canCopy: Bool {
        loaded == query && report?.empty == false && consent.allows(filter.customer?.sources, preview: previewID)
    }

    private var query: Query {
        Query(generation: store.generation, refresh: refresh, filter: filter, omniEnabled: omniEnabled, issue: store.issue)
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack {
                Text(Copy.title).font(.title2.bold())
                Spacer()
                Button(UI.refresh) { refresh = UUID() }
                Button(UI.done) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(Style.dayTop)
            Divider()
            Group {
                if loaded != query {
                    ProgressView().controlSize(.small)
                } else if let report {
                    if report.empty {
                        BlankState(symbol: UI.emptySymbol, title: UI.empty, detail: Copy.noData)
                    } else {
                        content(report)
                    }
                } else {
                    BlankState(symbol: UI.errorSymbol, title: UI.unavailable, detail: problem ?? UI.unavailable)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if filter.customer?.sources == .all, loaded == query, report?.empty == false {
                Toggle(UI.approve, isOn: Binding(
                    get: { canCopy },
                    set: { consent.set($0, for: previewID) }
                )).toggleStyle(.checkbox).padding(.top, Style.dayCountSpacing)
            }
            HStack {
                Text(notice ?? UI.privacy).font(.callout).foregroundStyle(Ink.secondary)
                Spacer()
                Button(UI.copy, action: copy).buttonStyle(.borderedProminent)
                    .disabled(!canCopy)
            }
            .padding(Style.dayTop)
        }
        .frame(width: UI.width, height: UI.height)
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
        .task(id: query) { await load(query) }
        .onChange(of: lens) { _, _ in notice = nil; previewID = UUID() }
    }

    private func content(_ value: WeekReflection) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Style.sectionGap) {
                VStack(alignment: .leading, spacing: Style.dayCountSpacing) {
                    HStack {
                        Text(value.dates)
                        Spacer()
                        Text(value.scope)
                    }
                    .font(.callout).foregroundStyle(Ink.secondary)
                    Text(value.effortSummary).font(.title3.bold())
                    Text(Copy.effortNote).font(.callout).foregroundStyle(Ink.secondary)
                    Text(value.planSummary).font(.title3.bold())
                    if value.planned > .zero {
                        ProgressView(value: Double(value.finished), total: Double(value.planned))
                            .tint(Style.done)
                    }
                    Text(value.outcomeSummary)
                    if let rest = value.outstandingSummary { Text(rest) }
                    Text(Copy.definition).font(.callout).foregroundStyle(Ink.secondary)
                }
                VStack(alignment: .leading, spacing: Style.dayCountSpacing) {
                    HStack {
                        Text(UI.timing).font(.headline)
                        Spacer()
                        Text(value.coverage).font(.callout).foregroundStyle(Ink.secondary)
                    }
                    Text(value.comparison).font(.title3.weight(.medium))
                    if !value.samples.isEmpty {
                        Divider()
                        ForEach(value.samples.prefix(UI.sampleLimit)) { sample in
                            HStack {
                                Text(sample.title).lineLimit(UI.titleLines).help(sample.title)
                                Spacer()
                                Text(Copy.timing(sample.estimate, actualSeconds: sample.actualSeconds))
                                    .foregroundStyle(sample.deltaSeconds > .zero ? Style.amber : Ink.secondary)
                                    .fixedSize()
                            }
                        }
                        if value.samples.count > UI.sampleLimit {
                            Text(UI.detail).font(.caption).foregroundStyle(Ink.secondary)
                        }
                    }
                    Text(Copy.timingNote).font(.callout).foregroundStyle(Ink.secondary)
                }
                .padding(Style.dayInset)
                .background(Ink.paper, in: RoundedRectangle(cornerRadius: Style.radius))
                VStack(alignment: .leading, spacing: Style.dayCountSpacing) {
                    HStack {
                        Text(UI.insights).font(.headline)
                        Spacer()
                        Picker(UI.lens, selection: $lens) {
                            ForEach(WeekReflection.Lens.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(width: UI.picker).help(UI.lensHint)
                    }
                    ForEach(value.insights(for: lens), id: \.self) { line in
                        Text(line).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .monospacedDigit()
            .padding(Style.sectionGap)
        }
    }

    private func load(_ request: Query) async {
        guard request == query else { return }
        previewID = UUID()
        notice = nil
        report = nil
        problem = request.issue
        guard request.issue == nil else { loaded = request; return }
        let catalog = request.omniEnabled ? store.catalog : nil
        let worker = Task.detached(priority: .userInitiated) {
            [items = store.items, preferences = store.preferences, dependencies = store.dependencies] in
            try WeekReflection(items: items, preferences: preferences, filter: request.filter,
                               catalog: catalog, dependencies: dependencies, now: .now)
        }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == query else { return }
            report = value
            PlanArchivePolicy.log.debug("Weekly reflection ready, planned=\(value.planned), comparable=\(value.samples.count)")
        } catch {
            guard !Task.isCancelled, request == query else { return }
            problem = error.localizedDescription
            PlanArchivePolicy.log.error("Weekly reflection unavailable")
        }
        loaded = request
    }

    private func copy() {
        guard canCopy, let report else { return }
        do {
            try store.checkRevision(query.generation)
            if store.preferences.group == .library { try store.taskLinks.checkRevision() }
        } catch {
            notice = PlanArchivePolicy.stale.message
            previewID = UUID()
            return
        }
        let board = NSPasteboard.general
        board.clearContents()
        notice = board.setString(report.summary(for: lens), forType: .string) ? UI.copied : UI.failed
    }
}
