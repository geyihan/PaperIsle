import SwiftUI
import IsleCore
import OSLog

enum CloseoutUI {
    static let title = "项目结案笔记"
    static let menu = "结案笔记…"
    static let name = "笔记标题"
    static let content = "结案正文"
    static let review = "## 经验与改进\n\n## 后续事项"
    static let privacy = "仅保存到本机个人知识库。编辑不会改变报告原稿或 OmniFocus 任务。"
    static let save = "保存本机笔记"
    static let attach = "关联到项目…"
    static let confirm = "关联到本机项目资料？"
    static let detail = "这篇笔记将出现在所选项目的资料中。不会向 OmniFocus 发送正文。"
    static let accept = "确认关联"
    static let saved = "笔记已保存。可单独关联到项目，也可直接关闭。"
    static let linked = "笔记已保存并关联到本机项目。"
    static let discard = "放弃尚未保存的笔记编辑？"
    static let cancel = "取消"
    static let symbol = "doc.badge.checkmark"
    static let unavailable = Problem("来源、授权或本机资料不可用，请重新核对交付报告。")
    static let exists = Problem("本版报告的笔记标识已使用。请在个人知识库核对，未覆盖或重复创建。")
    static let empty = Problem("请输入结案正文。")
    static let invalidContents = Problem("标题需为单行且不超过 \(Policy.maxName) 字，正文不超过 \(Policy.maxNote) 字。请检查空格和控制字符。")
    static let lineLimit = 2
    static let failed = "未能确认笔记保存结果，请先核对本机知识库。"
    static let linkFailed = "关联未完成。已保存的笔记仍在个人知识库，可在项目资料中手动关联。"
    static let destinationCount = 1
    static let compact: CGFloat = 476
    static let size = CGSize(width: 610, height: 456)
    static func omissions(missing: Int, unavailable: Int) -> String? {
        guard missing > .zero || unavailable > .zero else { return nil }
        return "未纳入失联任务 \(missing) 项、不可用资料 \(unavailable) 篇。此提示不写入笔记。"
    }
}

struct CloseoutSheet: View {
    private typealias UI = CloseoutUI
    private enum Prompt: String, Identifiable {
        case discard, attach
        var id: String { rawValue }
    }

    @ObservedObject var model: Workspace
    @ObservedObject var session: CloseoutSession
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    @UIState private var prompt: Prompt?
    @UIState private var problem: String?
    @UIState private var operation: Task<Void, Never>?
    let onSaved: () -> Void

    init(model: Workspace, session: CloseoutSession, onSaved: @escaping () -> Void) {
        self.model = model
        self.session = session
        store = model.plans
        sync = model.omniRefresh
        self.onSaved = onSaved
    }

    private var available: Bool {
        let source = session.source
        guard source.permit.current, model.companionEnabled, !sync.requiresRefresh, sync.reading == nil,
              store.generation == source.version, store.issue == nil, source.context.zone == TimeZone.current.identifier,
              let local = try? CloseoutSource.localShelf(model), local.mount == source.destination,
              local.library.revision == (session.saved?.revision ?? source.originalRevision) else { return false }
        for (id, stamp) in source.stamp.libraries where id != local.id {
            guard let shelf = model.shelves.first(where: { $0.id == id }),
                  (try? ReportSourceStamp.stamp(shelf)) == stamp else { return false }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DeliveryUI.gap) {
            HStack {
                Label(UI.title, systemImage: UI.symbol).font(.headline)
                Spacer()
                Text(session.audience.rawValue).foregroundStyle(.secondary)
            }
            if available {
                Text(verbatim: session.source.projectLabel).font(.subheadline)
                    .lineLimit(UI.lineLimit).help(Text(verbatim: session.source.projectLabel))
            }
            if session.saved != nil {
                Text(session.linked ? UI.linked : UI.saved)
                if !session.linked && !available { Text(UI.linkFailed).foregroundStyle(.secondary) }
            } else if available {
                Text(UI.privacy).font(.callout).foregroundStyle(.secondary)
                if let local = model.writable.first(where: { $0.mount == session.source.destination }) {
                    MCPDestinationNotice(library: local.library, folderID: nil)
                }
                if let omissions = session.omissions { Text(omissions).font(.callout) }
                TextField(UI.name, text: $session.title).accessibilityLabel(UI.name)
                TextEditor(text: $session.body)
                    .font(.body)
                    .accessibilityLabel(UI.content)
                    .border(Color(nsColor: .separatorColor))
            } else {
                Text(UI.unavailable.message).foregroundStyle(.secondary)
            }
            Spacer(minLength: .zero)
            if let problem { Text(verbatim: problem).foregroundStyle(.red).font(.callout) }
            Divider()
            HStack {
                Button(DeliveryUI.close) {
                    if session.saved == nil && session.edited { prompt = .discard }
                    else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Spacer()
                if session.busy { ProgressView().controlSize(.small) }
                if available && !session.linked {
                    if session.saved == nil {
                        Button(UI.save) { execute(attach: false) }.keyboardShortcut("s", modifiers: .command)
                    } else {
                        Button(UI.attach) { prompt = .attach }
                    }
                }
            }
        }
        .padding()
        .frame(minWidth: UI.compact, idealWidth: UI.size.width, maxWidth: UI.size.width)
        .frame(height: UI.size.height)
        .interactiveDismissDisabled()
        .disabled(operation != nil || session.busy)
        .onDisappear { operation?.cancel() }
        .onChange(of: available) { if !available { prompt = nil } }
        .alert(item: $prompt) { action in
            switch action {
            case .attach:
                let detail = session.source.projectLabel + PlanReport.Format.paragraph + UI.detail
                return Alert(title: Text(UI.confirm), message: Text(verbatim: detail),
                             primaryButton: .default(Text(UI.accept)) { execute(attach: true) },
                             secondaryButton: .cancel(Text(UI.cancel)))
            case .discard:
                return Alert(title: Text(UI.discard),
                             primaryButton: .destructive(Text(ReportDraftUI.discard)) { dismiss() },
                             secondaryButton: .cancel(Text(ReportDraftUI.cancel)))
            }
        }
    }

    private func execute(attach: Bool) {
        guard available, operation == nil, !session.busy else { return }
        guard (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else {
            problem = ReportDraftUI.marked
            return
        }
        problem = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                if attach { try await session.link(in: model) }
                else {
                    try await session.save(in: model)
                    onSaved()
                }
            } catch {
                ReportPolicy.log.warning("Project closeout operation stopped, linking \(attach, privacy: .public)")
                let reasons = [UI.invalidContents, UI.empty, UI.unavailable, UI.exists]
                let known = reasons.first { $0.message == (error as? Problem)?.message }
                problem = attach ? UI.linkFailed : known?.message ?? UI.failed
            }
        }
    }
}
