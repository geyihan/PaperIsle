import SwiftUI
import IsleCore

private enum HistoryLayout {
    static let sheet = CGSize(width: 800, height: 515)
    static let sidebar: CGFloat = 194
    static let inset: CGFloat = 20
    static let gap: CGFloat = 12
    static let small: CGFloat = 5
    static let lineInset: CGFloat = 3
    static let radius: CGFloat = 6
    static let signWidth: CGFloat = 14
    static let titleLines = 2
    static let tint = 0.10
}

struct DocumentHistorySheet: View {
    private enum Mode: String, CaseIterable {
        case compare = "对比当前版本"
        case original = "历史正文"
    }

    let entry: Entry
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var listing = DocumentHistory.Listing()
    @UIState private var selected: DocumentHistory.Record?
    @UIState private var comparison: HistoryComparison?
    @UIState private var mode = Mode.compare
    @UIState private var loading = true
    @UIState private var confirming = false
    @UIState private var issue = ""

    private var canRestore: Bool {
        entry.mode.writable && !model.inProgress && comparison?.identical == false && selected != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HistoryLayout.gap) {
            HStack {
                Label("版本历史", systemImage: "clock.arrow.circlepath").font(.title2.weight(.semibold))
                Text(entry.doc.title).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                if comparison != nil {
                    Picker("显示", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            Divider()
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if listing.records.isEmpty {
                BlankState(symbol: "clock", title: "没有可用的历史版本",
                           detail: "在本机编辑已有文档时，保存前的内容和原件会出现在这里。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: HistoryLayout.gap) {
                    versions
                    Divider()
                    if let comparison {
                        details(comparison).id(selected?.id)
                    } else if issue.isEmpty {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        BlankState(symbol: "exclamationmark.triangle", title: "无法预览这个版本", detail: "当前文档未受影响。")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            if listing.rejected > 0 {
                Text("有 \(listing.rejected) 条记录无法读取，原文件已保留。").font(.callout).foregroundStyle(.secondary)
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled).lineLimit(HistoryLayout.titleLines) }
            Divider()
            HStack {
                Text(entry.mode.writable
                     ? "每篇保留最近 \(DocumentHistory.PolicyValues.retained) 个本机版本，包含完整原件。"
                     : "当前知识库只读，可查看本机历史。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if model.inProgress { ProgressView().controlSize(.small) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("恢复为新版本…") { confirming = true }.disabled(!canRestore)
            }
        }
        .padding(HistoryLayout.inset)
        .frame(width: HistoryLayout.sheet.width, height: HistoryLayout.sheet.height)
        .disabled(model.inProgress)
        .interactiveDismissDisabled(model.inProgress)
        .task { await loadList() }
        .task(id: selected?.id) { await loadPreview() }
        .alert("将所选版本恢复为当前文档？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("恢复为新版本") { restore() }
        } message: {
            Text("先保存当前版本，再恢复标题、正文、标签、属性、链接和附件。目录与排序位置保持不变。共享库中的其他读者也会看到这次修改。")
        }
    }

    private var versions: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: HistoryLayout.small) {
                ForEach(listing.records) { record in
                    Button {
                        guard selected != record else { return }
                        comparison = nil
                        issue = ""
                        selected = record
                    } label: {
                        VStack(alignment: .leading, spacing: HistoryLayout.small) {
                            Text(record.created.formatted(date: .numeric, time: .standard)).font(.callout.weight(.medium))
                            Text(record.title).lineLimit(HistoryLayout.titleLines)
                            Text("\(record.sourceCount) 份资料").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(HistoryLayout.gap)
                        .background(selected == record ? Ink.selected : Color.clear,
                                    in: RoundedRectangle(cornerRadius: HistoryLayout.radius))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }.frame(width: HistoryLayout.sidebar)
    }

    private func details(_ value: HistoryComparison) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: HistoryLayout.gap) {
                if mode == .original {
                    Text(value.previous.title).font(.title3.weight(.medium))
                    Text(value.previous.body.isEmpty ? "此版本没有手写正文。" : value.previous.body)
                } else if value.identical {
                    Text("当前内容与所选版本相同。").foregroundStyle(.secondary)
                } else {
                    Text("−   历史版本　　 +   当前版本").font(.callout).foregroundStyle(.secondary)
                    ForEach(value.fields) { field in
                        VStack(alignment: .leading, spacing: HistoryLayout.small) {
                            Text(field.label).font(.headline)
                            line(.removed, field.old)
                            line(.added, field.new)
                        }
                    }
                    if !value.lines.isEmpty {
                        Text(value.grouped ? "正文 · 仅展示变化区段" : "正文").font(.headline)
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(value.lines) { row in line(row.kind, row.content) }
                        }
                    }
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, HistoryLayout.small)
        }
    }

    private func line(_ kind: HistoryComparison.Line.Kind, _ text: String) -> some View {
        let color: Color = kind == .same ? .clear : (kind == .added ? .green : .red)
        return HStack(alignment: .top, spacing: HistoryLayout.small) {
            Text(kind.rawValue).foregroundStyle(color).fontWeight(.medium).frame(width: HistoryLayout.signWidth)
            Text(text.isEmpty ? " " : text).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(HistoryLayout.lineInset)
        .background(color.opacity(HistoryLayout.tint))
    }

    private func loadList() async {
        defer { loading = false }
        let key = entry.id
        do {
            let result = try await Task.detached { try DocumentHistory.list(key) }.value
            guard !Task.isCancelled else { return }
            listing = result
            selected = result.records.first
        } catch { issue = error.localizedDescription }
    }

    private func loadPreview() async {
        guard let item = selected else { return }
        let current = entry.doc, key = entry.id
        do {
            let value = try await Task.detached {
                let previous = try DocumentHistory.preview(item, for: key)
                return HistoryComparison(previous: previous, current: current)
            }.value
            guard !Task.isCancelled, item == selected else { return }
            comparison = value
        } catch {
            guard !Task.isCancelled, item == selected else { return }
            issue = error.localizedDescription
        }
    }

    private func restore() {
        guard canRestore, let item = selected else { return }
        Task {
            do { try await model.restoreHistory(item, for: entry) }
            catch { issue = error.localizedDescription }
        }
    }
}
