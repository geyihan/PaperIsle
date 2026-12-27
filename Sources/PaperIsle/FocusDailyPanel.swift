import SwiftUI
import IsleCore
import OSLog

private enum FocusDailyUI {
    static let destination = "内部日报"
    static let choose = "选择草稿…"
    static let new = "新建本机日报草稿"
    static let refresh = "重新读取"
    static let scope = "日报范围"
    static let addition = "追加到工作总结（含分隔换行）"
    static let original = "原工作总结"
    static let full = "查看追加后的日报全文"
    static let hint = "仅列出同一天、同一范围且可追加的工作日报。确认后保留原版本。"
    static let confirmNew = "确认新建草稿"
    static let confirmAppend = "确认追加"
    static let created = "已新建本机工作日报草稿，所选文字已写入工作总结。"
    static let appended = "已追加至本机日报的工作总结，原版本已保留。"
    static let failed = "无法核对日报或来源。请重新读取后核对。"
    static let rejected = "Focus daily draft operation rejected"
    static let identifierLength = 8

    static func label(_ draft: ReportArchive.Listing) -> String {
        let saved = draft.saved.formatted(date: .numeric, time: .standard)
        return [saved, String(draft.id.uuidString.prefix(identifierLength))]
            .joined(separator: PlanReport.Format.separator)
    }

    static func message(_ error: Error) -> String {
        ReportPolicy.log.warning("\(rejected, privacy: .public)")
        let safe = [FocusDailyRule.day, FocusDailyRule.scope, FocusDailyRule.local, FocusDailyRule.manual,
                    FocusDailyRule.history, FocusDailyRule.expired, FocusSendGuard.duplicate, FocusJotPolicy.stale,
                    FocusDailyRule.limit, WorkDayInput.unavailable, PlanWorkScope.outside,
                    OmniWritePolicy.pending, ReportPolicy.full]
        guard let reason = error as? Problem else { return failed }
        if reason.message == ReportPolicy.stale.message { return FocusDailyRule.expired.message }
        return safe.first(where: { $0.message == reason.message })?.message ?? failed
    }
}

struct FocusDailyPanel: View {
    private typealias UI = FocusDailyUI
    private enum Destination: Hashable { case choose, new, draft(UUID) }
    private struct Request: Equatable {
        let date: Date
        let stamp: MaterialReviewStamp
        let session: UUID?
        let permit: UUID
        let reload: UUID
    }
    private struct Selection {
        let request: Request
        let service: FocusDailyAppend
        let drafts: [ReportArchive.Listing]
    }

    @ObservedObject var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    let target: FocusMaterialTarget
    let text: String
    @Binding var busy: Bool
    let finished: (String) -> Void

    @UIState private var date = PlanPolicy.calendar.startOfDay(for: .now)
    @UIState private var reload = UUID()
    @UIState private var selection: Selection?
    @UIState private var destination = Destination.choose
    @UIState private var issue: String?

    init(model: Workspace, target: FocusMaterialTarget, text: String, busy: Binding<Bool>,
         finished: @escaping (String) -> Void) {
        self.model = model
        self.target = target
        self.text = text
        _busy = busy
        self.finished = finished
        store = model.plans
        sync = model.omniRefresh
        writes = model.omniWrites
    }

    private var request: Request {
        Request(date: date, stamp: MaterialReviewStamp(model, customer: model.focusSession?.returnFilter.customer),
                session: model.focusSession?.id, permit: sync.permit.identity, reload: reload)
    }

    var body: some View {
        let current = request
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                DatePicker(WorkDayUI.date, selection: $date, in: PlanPolicy.earliest...max(PlanPolicy.earliest, .now),
                           displayedComponents: .date)
                    .fixedSize()
                Spacer()
                Button(UI.refresh) { reload = UUID() }
            }
            if let selection, selection.request == current {
                Picker(UI.destination, selection: $destination) {
                    Text(UI.choose).tag(Destination.choose)
                    Text(UI.new).tag(Destination.new)
                    ForEach(selection.drafts) { draft in
                        Text(verbatim: UI.label(draft)).tag(Destination.draft(draft.id))
                    }
                }
                switch destination {
                case .choose:
                    Text(UI.hint).font(.callout).foregroundStyle(.secondary)
                case .new:
                    review(selection, draft: nil)
                case .draft(let id):
                    if let draft = selection.drafts.first(where: { $0.id == id }) {
                        review(selection, draft: draft)
                    }
                }
            } else if let issue {
                Text(verbatim: issue).foregroundStyle(.red)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .disabled(busy)
        .task(id: current) { await load(current) }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            reload = UUID()
        }
    }

    private func review(_ selection: Selection, draft: ReportArchive.Listing?) -> some View {
        FocusDailyReview(model: model, service: selection.service, date: selection.request.date,
                         stamp: selection.request.stamp, draft: draft, text: text, busy: $busy, finished: finished)
            .id(destination)
            .id(Data(text.utf8))
    }

    private func load(_ current: Request) async {
        selection = nil
        destination = .choose
        issue = nil
        do {
            try FocusSendGuard.validate(text)
            let service = try FocusDailyAppend(model: model, target: target)
            let drafts = try await service.drafts(on: current.date, in: model)
            guard !Task.isCancelled, request == current else { return }
            selection = Selection(request: current, service: service, drafts: drafts)
        } catch {
            guard !Task.isCancelled, request == current else { return }
            issue = UI.message(error)
        }
    }
}

/// Choosing a different destination destroys this view and its pending preview.
/// Nothing is persisted until the separate confirmation action is invoked.
private struct FocusDailyReview: View {
    private typealias UI = FocusDailyUI
    let model: Workspace
    let service: FocusDailyAppend
    let date: Date
    let stamp: MaterialReviewStamp
    let draft: ReportArchive.Listing?
    let text: String
    @Binding var busy: Bool
    let finished: (String) -> Void

    @UIState private var preview: FocusDailyAppend.Preview?
    @UIState private var issue: String?
    @UIState private var submission: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            if let preview, preview.addition.utf8.elementsEqual(text.utf8) {
                ScrollView {
                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                        LabeledContent(UI.scope) { Text(verbatim: preview.scope) }
                        Divider()
                        Text(UI.addition).font(.headline)
                        Text(verbatim: preview.insertion).font(.system(.body, design: .monospaced))
                        if !preview.original.isEmpty {
                            DisclosureGroup(UI.original) { block(preview.original) }
                        }
                        DisclosureGroup(UI.full) { block(preview.markdown) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(MistLayout.gap)
                }
                .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                HStack {
                    Text(WorkDayUI.count(preview.summary, limit: WorkDayReport.summaryLimit))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button(draft == nil ? UI.confirmNew : UI.confirmAppend) { confirm(preview) }
                        .buttonStyle(.borderedProminent)
                }
            } else if let issue {
                Text(verbatim: issue).foregroundStyle(.red)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task { await prepare() }
        .onDisappear { submission?.cancel() }
    }

    private func block(_ value: String) -> some View {
        Text(verbatim: value).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func prepare() async {
        do {
            let result = try await service.preview(on: date, draft: draft, text: text, in: model)
            try Task.checkCancellation()
            preview = result
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [store = model.plans, stamp] in try await store.monitorRevision(stamp.version) }
                group.addTask { [files = model.files, stamp] in try await stamp.monitorAccess(files) }
                if result.usesLinks {
                    group.addTask { [links = model.taskLinks] in try await links.monitorRevision() }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            guard !Task.isCancelled else { return }
            preview = nil
            issue = UI.message(error)
        }
    }

    private func confirm(_ result: FocusDailyAppend.Preview) {
        guard !busy, submission == nil, preview?.id == result.id,
              result.addition.utf8.elementsEqual(text.utf8) else { return }
        busy = true
        submission = Task { @MainActor in
            defer { submission = nil; busy = false }
            do {
                try await service.confirm(result, in: model)
                preview = nil
                finished(draft == nil ? UI.created : UI.appended)
            } catch {
                preview = nil
                issue = UI.message(error)
            }
        }
    }
}
