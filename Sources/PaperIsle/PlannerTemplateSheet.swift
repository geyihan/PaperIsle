import SwiftUI
import IsleCore
import OSLog

enum PlannerTemplateUI {
    static let columns = "列模板", views = "视图模板"
    static let columnHelp = "仅替换列名、顺序和在制上限。任务、标签和自动归列保持不变。点列设置的“保存”后生效。"
    static let viewHelp = "按今天重新计算日期。保留当前工作范围、客户、来源和搜索条件。"
    static let saved = "我的模板", standard = "内置模板", cancel = "取消", apply = "套用"
    static let save = "保存为模板", name = "输入模板名称", reload = "重新载入"
    static let remove = "删除模板", deleteSymbol = "trash", restore = "撤销套用"
    static let symbol = "rectangle.3.group", gridLabel = "时间网格"
    static let duplicate = Problem("名称与内置模板重复，请换一个名称。")
    static let stale = Problem("当前页面或模板已变化，请重新打开。")
    static let invalid = "此视图不支持保存模板。"
    static let width: CGFloat = 470, listHeight: CGFloat = 318
    static let titleLines = 1
    static let limitSeparator = " / ", separator = " · "
    static let columnFile = "planner-column-templates.json"
    static let listLabel = "清单", timeLabel = "时间轴", unfinished = "仅未完成"
    static let showDone = "显示完成", hideDone = "隐藏完成", rail = "显示未分级", available = "隐藏不可用"
    static let daily = "按日", weekly = "按周", viewApplied = "已应用视图模板"
    static let captureColumn = "保存当前列设置", captureView = "保存当前视图"
    static func confirm(_ name: String) -> String { "删除“\(name)”后，当前设置和任务不会改变。" }
    static func savedMessage(_ name: String) -> String { "已保存“\(name)”" }
}

extension TaskBoardColumnTemplate: PlannerTemplateRecord {
    static var archiveFile: String { PlannerTemplateUI.columnFile }

    var detail: String {
        columns.map { entry in
            entry.title + (entry.limit.map { PlannerTemplateUI.limitSeparator + String($0) } ?? "")
        }.joined(separator: PlannerTemplateUI.separator)
    }
}

/// The library owns its own revision. Saving a reusable template is separate
/// from applying the layout or committing a board settings draft.
struct PlannerTemplateSheet<Value: PlannerTemplateRecord>: View {
    private typealias UI = PlannerTemplateUI
    private typealias Store = PlannerTemplateStore<Value>
    let title: String
    let hint: String
    let home: URL?
    let captureTitle: String
    let presets: () throws -> [Value]
    let detail: (Value) -> String
    let capture: ((String) throws -> Value)?
    let apply: (Value) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @UIState private var snapshot: Store.Snapshot?
    @UIState private var builtins: [Value] = []
    @UIState private var name = ""
    @UIState private var error: String?
    @UIState private var notice: String?
    @UIState private var pending: Value?
    @UIState private var applied = false

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text(title).font(.title2.bold())
            Text(hint).font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.gap) {
                    if let snapshot, !snapshot.values.isEmpty {
                        Text(UI.saved).font(.headline)
                        ForEach(snapshot.values.reversed()) { value in row(value, stored: true) }
                        Divider()
                    }
                    Text(UI.standard).font(.headline)
                    ForEach(builtins) { value in row(value, stored: false) }
                }
            }
            .frame(height: UI.listHeight)
            if snapshot != nil, capture != nil {
                Divider()
                Text(captureTitle).font(.headline)
                HStack {
                    TextField(UI.name, text: $name).textFieldStyle(.roundedBorder).onSubmit(save)
                    Button(UI.save, action: save).disabled(name.clean.isEmpty)
                }
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            else if let notice { Text(notice).foregroundStyle(Ink.accent).lineLimit(UI.titleLines) }
            HStack {
                if home != nil { Button(UI.reload, action: load) }
                Spacer()
                Button(UI.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin).frame(width: UI.width).mistSheet().disabled(applied)
        .onAppear(perform: load)
        .alert(UI.remove, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { value in
            Button(UI.remove, role: .destructive) { remove(value) }
            Button(UI.cancel, role: .cancel) {}
        } message: { value in Text(UI.confirm(value.name)) }
    }

    private func row(_ value: Value, stored: Bool) -> some View {
        HStack(spacing: MistLayout.gap) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: value.name).font(.body.weight(.medium)).lineLimit(UI.titleLines)
                Text(verbatim: detail(value)).font(.caption).foregroundStyle(Ink.secondary)
                    .lineLimit(UI.titleLines).truncationMode(.middle).help(detail(value))
            }
            Spacer(minLength: MistLayout.gap)
            if stored {
                Button(UI.remove, systemImage: UI.deleteSymbol, role: .destructive) { pending = value }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help(UI.remove)
            }
            Button(UI.apply) {
                guard !applied else { return }
                do {
                    try value.validate()
                    if stored {
                        guard let home, try Store(home: home).read().values.contains(value) else { throw UI.stale }
                    }
                    try apply(value)
                    applied = true
                    dismiss()
                } catch { self.error = error.localizedDescription }
            }
            .controlSize(.small)
        }
    }

    private func load() {
        do {
            snapshot = nil
            builtins = try presets()
            if let home { snapshot = try Store(home: home).read() }
            error = nil
            notice = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        guard let home, let snapshot, let capture else { return }
        do {
            try PlanPolicy.checkInput(name, UI.name, limit: Store.maxName)
            let value = try capture(name.clean)
            guard !builtins.contains(where: { Organization.key($0.name) == Organization.key(value.name) })
            else { throw UI.duplicate }
            self.snapshot = try Store(home: home).adding(value, to: snapshot)
            notice = UI.savedMessage(value.name)
            error = nil
            name = ""
        } catch { self.error = error.localizedDescription }
    }

    private func remove(_ value: Value) {
        guard let home, let snapshot else { return }
        do {
            self.snapshot = try Store(home: home).removing(value.id, from: snapshot)
            notice = nil
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

struct TaskBoardColumnTemplateControl: View {
    private typealias UI = PlannerTemplateUI
    private typealias ColumnTemplate = TaskBoardColumnTemplate
    @Binding var state: TaskBoardState
    let home: URL?
    @UIState private var presented = false
    @UIState private var undo: (before: TaskBoardState, after: TaskBoardState)?

    var body: some View {
        HStack {
            if let undo, state == undo.after {
                Button(UI.restore) {
                    guard state == undo.after else { return }
                    state = undo.before
                    self.undo = nil
                }
            }
            Button(UI.columns, systemImage: UI.symbol) { presented = true }
        }
        .sheet(isPresented: $presented) {
            PlannerTemplateSheet<ColumnTemplate>(title: UI.columns, hint: UI.columnHelp, home: home,
                captureTitle: UI.captureColumn, presets: {
                    try ColumnTemplate.Preset.allCases.map {
                        try ColumnTemplate(name: $0.rawValue, state: $0.applying(to: .init()))
                    }
                }, detail: { $0.detail }, capture: { try ColumnTemplate(name: $0, state: state) },
                apply: { template in
                    let next = try template.applying(to: state)
                    guard next != state else { return }
                    undo = (state, next)
                    state = next
                    PlanArchivePolicy.log.info("Applied board column template to draft")
                }).paperTint()
        }
    }
}
