import SwiftUI
import IsleCore
import OSLog

enum SaveAllPolicy {
    static let symbol = "square.and.arrow.down.on.square"
    static let shortcut = KeyboardShortcut(KeyEquivalent(Character(TabPolicy.saveKey)), modifiers: [.command, .option])
    static let label = "全部保存 ⌥⌘S"
    static let none = "没有待保存的笔记"
    static let missing = "请补全标题、正文或检查文档属性。"
    static let review = "请先核对草稿中的附件操作。"
    static let interrupted = "保存已取消，修改仍保留在标签中。"
    static let width: CGFloat = 330, height: CGFloat = 260, inset: CGFloat = 14, spacing: CGFloat = 6
}

struct EditorSaveReport: Identifiable {
    struct Issue: Identifiable {
        let id: UUID
        let title: String
        let library: String
        let reason: String
    }

    let id = UUID()
    var saved = 0
    var issues = [Issue]()
    var summary: String {
        if issues.isEmpty { return saved == .zero ? SaveAllPolicy.none : "已保存 \(saved) 篇笔记" }
        return "已保存 \(saved) 篇，需核对 \(issues.count) 篇"
    }
}

extension Workspace {
    /// Keep selection, focus, undo stacks and pending visits untouched. Each writer
    /// resolves its current library immediately before saving, including after a
    /// preceding tab committed a newer revision of the same library.
    func saveAllEditors() async -> EditorSaveReport? {
        guard panel == nil, !inProgress, !leavingEditors, closingEditor == nil, editors.batchTarget == nil else {
            return nil
        }
        guard activeEditor?.markdown?.view?.inlineTable.finish() != false, canSwitchEditor else {
            notify(MarkdownPolicy.composition.localizedDescription)
            return nil
        }
        let candidates = editorTabs.filter { !$0.isReadOnly && $0.hasEdits }
        var result = EditorSaveReport()
        defer { editors.batchTarget = nil }
        for tab in candidates {
            editors.batchTarget = tab
            let shelf = writable.first { tab.acceptsCommandTarget($0.library) }
            let issue: String
            if Task.isCancelled || panel != nil {
                issue = SaveAllPolicy.interrupted
            } else if tab.pendingInput {
                issue = MarkdownPolicy.composition.localizedDescription
            } else if shelf == nil || tab.sourceChanged || editor(for: tab.key) !== tab {
                issue = WritingPolicy.stale.message
            } else if tab.input.needsAttachmentReview {
                issue = SaveAllPolicy.review
            } else if !tab.ready {
                issue = SaveAllPolicy.missing
            } else if await tab.finish(.save, dismiss: false) {
                result.saved += 1
                guard !tab.draftIssue.isEmpty else { continue }
                issue = tab.draftIssue
            } else {
                issue = tab.error.isEmpty ? SaveAllPolicy.interrupted : tab.error
            }
            result.issues.append(.init(id: tab.id, title: tab.tabName, library: shelf?.displayName ?? "", reason: issue))
        }
        Desktop.log.info("Save all finished, saved \(result.saved, privacy: .public), review \(result.issues.count, privacy: .public)")
        if result.issues.isEmpty { notify(result.summary) }
        return result
    }
}

struct SaveAllButton: View {
    @ObservedObject var model: Workspace
    @UIState private var report: EditorSaveReport?
    private typealias Style = SaveAllPolicy

    var body: some View {
        IconButton(Style.symbol, Style.label) {
            Task {
                if let result = await model.saveAllEditors(), !result.issues.isEmpty { report = result }
            }
        }
        .keyboardShortcut(Style.shortcut)
        .disabled(model.panel != nil || model.editors.batchTarget != nil)
        .popover(item: $report, arrowEdge: .bottom) { result in
            VStack(alignment: .leading, spacing: Style.spacing) {
                Text(result.summary).font(.headline)
                ScrollView {
                    ForEach(result.issues) { item in
                        Button {
                            report = nil
                            model.activateEditor(item.id)
                        } label: {
                            VStack(alignment: .leading, spacing: Style.spacing) {
                                Text(item.title).fontWeight(.medium).lineLimit(1)
                                Text(item.library).font(.caption).foregroundStyle(Ink.secondary)
                                Text(item.reason).font(.callout).foregroundStyle(Ink.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(.vertical, Style.spacing)
                        Divider()
                    }
                }.frame(height: Style.height)
            }.padding(Style.inset).frame(width: Style.width)
        }
    }
}
