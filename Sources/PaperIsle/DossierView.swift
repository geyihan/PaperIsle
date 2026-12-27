import SwiftUI
import IsleCore
import OSLog

private enum DossierUI {
    enum Panel: String, CaseIterable {
        case insights = "智能总结", timeline = "进度与改期", decisions = "资料与决策", history = "历史对照"
    }

    static let title = "项目知识档案", symbol = "books.vertical"
    static let hint = "查看项目进度、关联资料和已确认的本机历史"
    static let privacy = "总结按本机规则生成。档案内容不写入对外报告，也不会发送到 OmniFocus。"
    static let sections = "档案内容"
    static let loading = "正在核对项目来源…", inspecting = "正在核对原文…"
    static let saving = "正在保存本机快照…", saved = "已保存本机快照。"
    static let failed = "无法核实项目范围、授权或本机资料。请重新核对交付报告的来源。"
    static let stale = "来源、授权或本机历史已变化，档案已清空。请重新打开交付报告。"
    static let uncertain = "无法确认快照保存结果。请重新打开档案核对历史。"
    static let retiredLog = "Retired project dossier view"
    static let titleLines = 1
    static func identity(_ dossier: ProjectDossier) -> String {
        [dossier.folderPath, dossier.delivery.name, "项目标识 " + dossier.projectID]
            .compactMap { $0 }.joined(separator: PlanReport.Format.separator)
    }
}

struct DossierButton: View {
    @ObservedObject var model: Workspace
    let input: DeliveryInput
    let page: ProjectDelivery
    @UIState private var showing = false

    var body: some View {
        Button(DossierUI.title, systemImage: DossierUI.symbol) { showing = true }
            .help(DossierUI.hint)
            .sheet(isPresented: $showing) {
                DossierView(model: model, input: input, page: page)
            }
    }
}

private struct DossierView: View {
    private typealias UI = DossierUI
    private typealias Session = ProjectDossierSession
    @ObservedObject var model: Workspace
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @ObservedObject private var transfer: TaskTransfer
    let input: DeliveryInput
    let page: ProjectDelivery
    @Environment(\.dismiss) private var dismiss
    @UIState private var session: Session?
    @UIState private var panel = UI.Panel.insights
    @UIState private var issue: String?
    @UIState private var saved = false
    @UIState private var watcher: Task<Void, Never>?
    @UIState private var saving: Task<Void, Never>?

    init(model: Workspace, input: DeliveryInput, page: ProjectDelivery) {
        self.model = model
        self.input = input
        self.page = page
        plans = model.plans
        links = model.taskLinks
        sync = model.omniRefresh
        writes = model.omniWrites
        transfer = model.taskTransfer
    }

    var body: some View {
        let current = session?.current(model) ?? true
        VStack(alignment: .leading, spacing: DeliveryUI.gap) {
            HStack {
                Label(UI.title, systemImage: UI.symbol).font(.headline)
                Spacer()
                Button(DeliveryUI.close) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(saving != nil)
            }
            if current, let session {
                content(session).id(session.id)
            } else {
                Group {
                    if let issue { Text(verbatim: issue).foregroundStyle(.secondary) }
                    else if !current { Text(UI.stale).foregroundStyle(.secondary) }
                    else { ProgressView(saving == nil ? UI.loading : UI.saving) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            Text(UI.privacy).font(.caption).foregroundStyle(.secondary)
        }
        .padding().frame(width: DeliveryUI.size.width, height: DeliveryUI.size.height)
        .interactiveDismissDisabled(saving != nil)
        .task { await load() }
        .onChange(of: current) { _, valid in if !valid { retire(UI.stale) } }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            if session != nil { retire(UI.stale) }
        }
        .onDisappear { watcher?.cancel(); saving?.cancel() }
    }

    @ViewBuilder private func content(_ snapshot: Session) -> some View {
        let dossier = snapshot.dossier
        HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
            Text(verbatim: dossier.delivery.name).font(.title3.bold())
                .lineLimit(UI.titleLines).help(Text(verbatim: UI.identity(dossier)))
                .accessibilityLabel(Text(verbatim: UI.identity(dossier)))
            if let path = dossier.folderPath {
                Text(verbatim: path).lineLimit(UI.titleLines).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(Text(verbatim: path))
            }
            Spacer(minLength: .zero)
            Text(verbatim: input.context.filter.sources.label).font(.caption).fixedSize()
        }
        Picker(UI.sections, selection: $panel) {
            ForEach(UI.Panel.allCases, id: \.self) { section in Text(section.rawValue).tag(section) }
        }.navigationSegments()
        ScrollView {
            Group {
                switch panel {
                case .insights:
                    insights(dossier.insights)
                case .timeline:
                    DossierTimelinePanel(timeline: dossier.timeline)
                case .decisions:
                    DossierSources(model: model, snapshot: snapshot) {
                        if session?.id == snapshot.id { retire(UI.stale) }
                    }
                case .history:
                    DossierHistoryPanel(history: dossier.history) { save(snapshot) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.id(panel)
        if saved && panel == .history { Text(UI.saved).foregroundStyle(Ink.accent) }
    }

    private func insights(_ result: ProjectDossierInsights) -> some View {
        LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(verbatim: result.coverage).font(.callout).foregroundStyle(.secondary)
            ForEach(result.sections) { section in
                Divider()
                Text(verbatim: section.title).font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(section.items) { item in
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        Text(verbatim: item.text)
                        Text(verbatim: item.source).font(.caption).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func load() async {
        do {
            let initial = try await Session.load(model, input: input, delivery: page)
            guard !Task.isCancelled else { return }
            present(initial)
        } catch {
            if !Task.isCancelled { retire(UI.failed) }
        }
    }

    private func present(_ snapshot: Session) {
        guard snapshot.current(model) else {
            retire(saved ? Session.savedButStale.message : UI.stale)
            return
        }
        session = snapshot
        watcher = Task { @MainActor in
            // Only cancellation is a normal end to the source monitor.
            _ = try? await snapshot.monitor(model)
            guard !Task.isCancelled, session?.id == snapshot.id else { return }
            retire(UI.stale)
        }
    }

    private func retire(_ message: String) {
        watcher?.cancel()
        watcher = nil
        session = nil
        issue = message
        ReportPolicy.log.warning("\(UI.retiredLog, privacy: .public)")
    }

    private func save(_ snapshot: Session) {
        guard session?.id == snapshot.id, saving == nil, panel == .history,
              snapshot.dossier.history.canConfirm else { return }
        guard snapshot.current(model) else { retire(UI.stale); return }
        // The confirmed write changes the monitored history. Retire this
        // edition first so its watcher cannot invalidate the new one.
        watcher?.cancel()
        watcher = nil
        session = nil
        saving = Task { @MainActor in
            defer { saving = nil }
            do {
                let next = try await snapshot.saveSnapshot(model)
                guard !Task.isCancelled else { return }
                saved = true
                present(next)
            } catch {
                guard !Task.isCancelled else { return }
                let committed = (error as? Problem)?.message == Session.savedButStale.message
                retire(committed ? Session.savedButStale.message : UI.uncertain)
            }
        }
    }
}

private struct DossierSources: View {
    @ObservedObject var model: Workspace
    let snapshot: ProjectDossierSession
    let invalidate: () -> Void
    @UIState private var key: EntryKey?
    @UIState private var preview: Entry?

    var body: some View {
        DossierDecisionsPanel(decisions: snapshot.dossier.decisions) { key = $0 }
            .disabled(key != nil)
            .overlay { if key != nil { ProgressView(DossierUI.inspecting) } }
            .task(id: key) { [key] in
                guard let key else { return }
                do {
                    let entry = try await snapshot.preview(key, in: model)
                    guard !Task.isCancelled, self.key == key else { return }
                    guard entry.id == key, snapshot.current(model) else { invalidate(); return }
                    preview = entry
                    self.key = nil
                } catch {
                    if !Task.isCancelled, self.key == key { invalidate() }
                }
            }
            .sheet(item: $preview) { entry in
                VStack {
                    if snapshot.current(model) {
                        MaterialPreview(entry: entry, quote: nil, canOpen: false, model: model)
                    } else { Text(DossierUI.stale) }
                    Button(DeliveryUI.close) { preview = nil }.keyboardShortcut(.cancelAction)
                }.padding(.bottom, MistLayout.interval)
            }
    }
}
