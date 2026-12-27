import SwiftUI
import Combine
import IsleCore
import OSLog

private enum FocusCompareUI {
    static let open = "对照阅读…"
    static let symbol = "rectangle.split.2x1"
    static let title = "对照阅读"
    static let choose = "选择本任务的两篇资料"
    static let primary = "主来源"
    static let supplement = "补充资料"
    static let begin = "开始对照"
    static let change = "重选资料"
    static let close = "关闭"
    static let checking = "正在核对资料与读取权限"
    static let unavailable = "当前任务需要两篇可读取、没有未保存编辑的资料。"
    static let expired = "任务、资料版本或读取权限无法核实，已停止对照。请刷新后重新打开。"
    static let line = 1
    static let titleLines = 2

    static func detail(_ entry: Entry, primary isPrimary: Bool) -> String {
        "\(isPrimary ? primary : supplement) · \(entry.libraryName)"
    }
}

struct FocusCompareButton: View {
    private typealias UI = FocusCompareUI
    @ObservedObject var model: Workspace
    let target: FocusMaterialTarget
    @UIState private var session: FocusCompareSession?
    @UIState private var issue = false

    var body: some View {
        if target.item.documentKeys.count >= FocusComparePair.count {
            Button(UI.open, systemImage: UI.symbol) {
                do {
                    session = try FocusCompareSession(model: model, target: target)
                    issue = false
                } catch {
                    issue = true
                    PlanArchivePolicy.log.warning("Rejected focus comparison request")
                }
            }
            .controlSize(.small)
            .disabled(model.inProgress)
            .sheet(item: $session) { current in
                FocusCompareSheet(model: model, session: current)
            }
            if issue { Text(UI.unavailable).font(.caption).foregroundStyle(Ink.secondary) }
        }
    }
}

struct FocusCompareSheet: View {
    private typealias UI = FocusCompareUI
    @ObservedObject var model: Workspace
    let session: FocusCompareSession
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @ObservedObject private var transfer: TaskTransfer
    @Environment(\.dismiss) private var dismiss
    @UIState private var expired = false
    @UIState private var authorized = false
    @UIState private var selected = [EntryKey]()
    @UIState private var request: [EntryKey]?
    @UIState private var pair: FocusComparePair?

    init(model: Workspace, session: FocusCompareSession) {
        self.model = model
        self.session = session
        plans = model.plans
        links = model.taskLinks
        sync = model.omniRefresh
        writes = model.omniWrites
        transfer = model.taskTransfer
        _request = UIState(initialValue: session.choices.count == FocusComparePair.count ? session.choices : nil)
    }

    var body: some View {
        let valid = !expired && session.current(in: model)
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Label(UI.title, systemImage: UI.symbol).font(.headline)
                Spacer(minLength: .zero)
                if valid, pair != nil, session.choices.count > FocusComparePair.count {
                    Button(UI.change) {
                        pair = nil
                        authorized = false
                        request = nil
                    }
                }
                Button(UI.close) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if valid {
                VStack(spacing: .zero) {
                    if let pair {
                        FocusComparePanes(model: model, pair: pair)
                    } else if authorized && request == nil {
                        chooser
                    } else {
                        ProgressView(UI.checking).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .task(id: request) { [request] in await load(request) }
                .task {
                    do { try await session.monitor(model) }
                    catch { invalidate() }
                }
            } else {
                Text(UI.expired).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: FocusComparePanes.minimumWidth, idealWidth: PlannerLayout.min.width,
               minHeight: FocusComparePanes.minimumHeight + PlannerLayout.topHeight,
               idealHeight: PlannerLayout.editorHeight)
        .padding(PlannerLayout.margin)
        .foregroundStyle(Ink.primary)
        .mistSheet()
        .onChange(of: valid, initial: true) { _, current in
            if !current { invalidate() }
        }
        // A tab can become dirty without publishing a Workspace change.
        .onReceive(Publishers.MergeMany(model.editorTabs.filter { session.choices.contains($0.key) }
            .map(\.objectWillChange)).receive(on: RunLoop.main)) { _ in
            if !session.current(in: model) { invalidate() }
        }
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text(UI.choose).font(.callout)
            List(session.choices, id: \.self) { key in
                if let entry = model.materialEntry(key) {
                    let checked = selected.contains(key)
                    Toggle(isOn: Binding(get: { selected.contains(key) }, set: { set(key, checked: $0) })) {
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            Text(verbatim: entry.doc.title).lineLimit(UI.titleLines).truncationMode(.middle)
                            Text(verbatim: UI.detail(entry, primary: session.target.item.key == key))
                                .lineLimit(UI.line).font(.caption).foregroundStyle(Ink.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!checked && selected.count >= FocusComparePair.count)
                    .padding(.vertical, MistLayout.compact)
                }
            }
            HStack {
                Spacer()
                Button(UI.begin) {
                    guard selected.count == FocusComparePair.count else { return }
                    request = selected
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected.count != FocusComparePair.count)
            }
        }
    }

    private func set(_ key: EntryKey, checked: Bool) {
        guard request == nil, session.choices.contains(key) else { return }
        if !checked { selected.removeAll { $0 == key } }
        else if selected.count < FocusComparePair.count, !selected.contains(key) { selected.append(key) }
    }

    private func load(_ keys: [EntryKey]?) async {
        do {
            if let keys {
                guard keys.count == FocusComparePair.count, let left = keys.first, let right = keys.last
                else { throw MaterialPolicy.invalid }
                try await session.display(left: left, right: right, in: model) { result in
                    guard request == keys, !expired else { return }
                    pair = result
                }
            } else {
                try await session.authorize(in: model)
                guard request == nil, !expired else { return }
                try session.publishIfCurrent(in: model) { authorized = true }
            }
        } catch {
            if request == keys { invalidate() }
        }
    }

    private func invalidate() {
        guard !Task.isCancelled, !expired else { return }
        expired = true
        authorized = false
        pair = nil
        selected.removeAll()
        PlanArchivePolicy.log.warning("Retired focus comparison after failed verification")
    }
}
