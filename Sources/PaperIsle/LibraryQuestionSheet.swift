import SwiftUI
import IsleCore

enum QuestionUI {
    static let panelID = "libraryQuestion", title = "库内问答", command = title + "…"
    static let symbol = "text.bubble", prompt = "输入问题，例如「备份周期是多少？」"
    static let ask = "提问", stop = "停止", close = "关闭", busy = "正在查找原文…"
    static let unavailable = "目录正在更新或当前无法提问。"
    static let open = "回到原文", verifying = "正在核对原文…"
    static let cannotOpen = "原文暂时不可用或正在编辑，请检查文档状态后重新提问。"
    static let privacy = "只查找本机已载入的文字。问题和摘录不写入历史记录。"
    static let width: CGFloat = 680, height: CGFloat = 530, minimumWidth: CGFloat = 430, minimumHeight: CGFloat = 368
    static let gap: CGFloat = 12, small: CGFloat = 6, inset: CGFloat = 18, lines = 2

    static func scope(_ count: Int) -> String {
        count == 0 ? "当前筛选范围" : "仅勾选的 \(count) 篇"
    }
}

struct LibraryQuestionSheet: View {
    private typealias UI = QuestionUI
    @ObservedObject var model: Workspace
    @UIState private var session: QuestionPanelSession
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: Workspace, session: QuestionPanelSession? = nil) {
        self.model = model
        _session = UIState(initialValue: session ?? QuestionPanelSession())
    }

    var body: some View {
        let scope = QuestionPanelStamp(model)
        let label = UI.scope(scope.checked.count) + AnswerText.separator + SemanticUI.scopeText(model)
        VStack(alignment: .leading, spacing: UI.gap) {
            Label(UI.title, systemImage: UI.symbol).font(.title2.bold())
            Text(verbatim: label).lineLimit(UI.lines).help(label)
            HStack {
                TextField(UI.prompt, text: Binding(get: { session.text }, set: { session.edit($0) }))
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { if !session.busy { session.ask(model) } }
                if session.busy {
                    Button(UI.stop) { session.stop() }
                } else {
                    Button(UI.ask) { session.ask(model) }.disabled(!scope.ready || session.text.clean.isEmpty)
                }
            }
            Divider()
            content(scope).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                Text(UI.privacy).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(UI.close) { session.close(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(UI.inset)
        .frame(minWidth: UI.minimumWidth, idealWidth: UI.width, minHeight: UI.minimumHeight, idealHeight: UI.height)
        .onAppear { focused = true }
        .onChange(of: scope) { _, next in session.invalidateIfNeeded(next) }
        .onDisappear { session.close() }
    }

    @ViewBuilder private func content(_ scope: QuestionPanelStamp) -> some View {
        if let issue = session.issue {
            Text(verbatim: issue).foregroundStyle(.secondary)
        } else if !scope.ready {
            Text(scope.pendingChange ? QuestionPolicy.stale.message : UI.unavailable).foregroundStyle(.secondary)
        } else if session.busy {
            ProgressView(session.answer == nil ? UI.busy : UI.verifying).controlSize(.small)
        } else if session.stamp == scope, let answer = session.answer {
            ScrollView {
                VStack(alignment: .leading, spacing: UI.gap) {
                    Text(AnswerText.status(answer.state)).font(.headline)
                    Text(AnswerText.summary(answer.coverage)).foregroundStyle(.secondary)
                    if !answer.quotations.isEmpty {
                        Text(AnswerText.limitation).font(.callout).foregroundStyle(.secondary)
                        ForEach(answer.quotations) { quote in
                            Divider()
                            VStack(alignment: .leading, spacing: UI.small) {
                                Text(verbatim: quote.text).textSelection(.enabled)
                                HStack(alignment: .firstTextBaseline) {
                                    Text(verbatim: AnswerText.citation(quote)).font(.callout).foregroundStyle(.secondary)
                                    Spacer()
                                    Button(UI.open) { session.open(quote.id, in: model) }
                                        .fixedSize()
                                        .accessibilityLabel(UI.open + AnswerText.separator + AnswerText.citation(quote))
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text(AnswerText.limitation).foregroundStyle(.secondary)
        }
    }
}
