import SwiftUI
import IsleCore

struct SummarySheet: View {
    let entry: Entry
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var workspace: Workspace
    @UIState private var prompt = ""
    @UIState private var result = ""
    @UIState private var reviewing = false
    @UIState private var issue = ""
    @UIState private var operation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(reviewing ? "核对摘要与引用" : "发送前预览").font(.title2.weight(.semibold))
            Text(!reviewing
                 ? "确认后才调用本机 Codex CLI。以下内容会交给模型服务，可能使用网络和账户额度。每份资料只取前 \(Policy.pointsPerSource) 段，每段最多 \(Policy.excerptLength) 字。"
                 : "可修改草稿。保存后将追加到正文末尾，原始资料保持不变。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if !reviewing {
                ScrollView {
                    Text(prompt).lineSpacing(5).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { TextEditor(text: $result).font(.body).lineSpacing(5) }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if operation != nil { ProgressView().controlSize(.small); Text("等待 Codex 返回草稿…") }
                Spacer()
                Button(operation == nil ? "取消" : "取消生成") {
                    operation?.cancel()
                    dismiss()
                }.keyboardShortcut(.cancelAction).disabled(workspace.inProgress)
                if !reviewing {
                    Button("确认发送并生成") { generate() }
                        .disabled(prompt.isEmpty || operation != nil)
                } else {
                    Button("追加并保存") { append() }.disabled(result.clean.isEmpty || workspace.inProgress)
                }
            }
        }.padding(24).frame(width: Desktop.sheetWidth, height: 490)
            .onAppear {
                do { prompt = try SummaryEngine.preview(entry.doc) }
                catch { issue = error.localizedDescription }
            }
            .onDisappear { operation?.cancel() }
            .interactiveDismissDisabled(operation != nil || workspace.inProgress)
    }

    private func generate() {
        issue = ""
        operation = Task {
            defer { operation = nil }
            do {
                result = try await SummaryEngine.generate(prompt)
                reviewing = true
            }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }

    private func append() {
        var doc = entry.doc
        doc.body = [doc.body, result.clean].filter { !$0.isEmpty }.joined(separator: "\n\n")
        Task {
            do { try await workspace.save(doc, in: entry.library, files: []) }
            catch { issue = error.localizedDescription }
        }
    }
}
