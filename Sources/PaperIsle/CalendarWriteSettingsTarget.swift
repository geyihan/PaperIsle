import SwiftUI
import IsleCore
import OSLog

struct CalendarWriteTarget: Identifiable {
    let id = UUID()
    let project: CalendarTaskProjection.Project?
    let current: String?
}

struct CalendarWriteTargetPicker: View {
    private enum UI {
        static let search = "搜索账号或日历名称", hint = "这里只列出可写的 Apple 日历。"
        static let add = "新建日历…", create = "立即创建并选择", account = "所属账号", choose = "请选择账号"
        static let name = "日历名称", selected = "checkmark", back = "返回列表"
        static let disclosure = "日历会立即创建在所选账号下。取消写入设置不会删除新日历。"
        static let verify = "暂未确认创建结果。请先在 Apple 日历中核对，再重新载入写入设置。"
        static let height: CGFloat = 380
        static let oneAccount = 1
    }

    @ObservedObject var sync: CalendarSyncController
    let target: CalendarWriteTarget
    let directory: CalendarWriteDirectory
    let check: @MainActor () throws -> Void
    let apply: @MainActor (CalendarWriteTarget, String?, CalendarWriteDirectory) -> Void

    @Environment(\.dismiss) private var dismiss
    @UIState private var query = ""
    @UIState private var adding = false
    @UIState private var accountID: String?
    @UIState private var name = ""
    @UIState private var writing = false
    @UIState private var uncertain = false
    @UIState private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            let title = target.project?.fullName ?? CalendarWriteUI.destination
            Text(verbatim: title).font(.title3.weight(.semibold))
                .lineLimit(CalendarWriteUI.line).truncationMode(.middle).help(Text(verbatim: title))
                .padding(PlannerLayout.margin)
            if adding { creation } else { selection }
            Divider()
            HStack(spacing: MistLayout.interval) {
                if let problem { Text(verbatim: problem).font(.callout).foregroundStyle(.red) }
                Spacer(minLength: .zero)
                if writing { ProgressView().controlSize(.small) }
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if adding {
                    Button(UI.create) { create() }.mistPrimaryAction()
                        .disabled(accountID == nil || name.isEmpty || sync.busy || uncertain)
                } else {
                    Button(UI.add) {
                        accountID = directory.accounts.count == UI.oneAccount ? directory.accounts.first?.id : nil
                        name = target.project?.name ?? Policy.displayName
                        problem = nil
                        adding = true
                    }.disabled(directory.accounts.isEmpty || sync.busy)
                }
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(minHeight: PlanChoiceLayout.footerHeight)
        }
        .frame(width: Desktop.sheetWidth, height: UI.height)
        .disabled(writing)
        .interactiveDismissDisabled(writing)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private var selection: some View {
        let valid = PlanChoiceLayout.valid(query)
        let term = valid ? query.clean : ""
        let matches = term.isEmpty ? directory.targets : directory.targets.filter {
            $0.label.localizedCaseInsensitiveContains(term)
        }
        return VStack(spacing: MistLayout.interval) {
            HStack {
                PlanChoiceSearch(text: $query, prompt: UI.search)
                Button(target.project == nil ? CalendarWriteUI.skip : CalendarWriteUI.inherit) {
                    select(nil)
                }
            }.padding(.horizontal, PlannerLayout.margin)
            PlanChoiceList(valid: valid, empty: matches.isEmpty, hint: UI.hint) {
                ForEach(matches) { option in
                    Button {
                        select(option.id)
                    } label: {
                        HStack {
                            Text(verbatim: option.label).lineLimit(CalendarWriteUI.line).truncationMode(.middle)
                            Spacer()
                            if option.id == target.current { Image(systemName: UI.selected).foregroundStyle(Ink.accent) }
                        }
                        .padding(.horizontal, MistLayout.interval)
                        .frame(height: PlanChoiceLayout.rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: option.label))
                    .accessibilityAddTraits(option.id == target.current ? .isSelected : [])
                }
            }
        }
    }

    private var creation: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Picker(UI.account, selection: $accountID) {
                Text(UI.choose).tag(nil as String?)
                ForEach(directory.accounts) { account in
                    Text(verbatim: account.label).tag(Optional(account.id))
                }
            }
            TextField(UI.name, text: $name)
            Text(UI.disclosure).font(.callout).foregroundStyle(Ink.secondary)
            Button(UI.back) { adding = false; problem = nil }.disabled(uncertain)
            Spacer()
        }.padding(PlannerLayout.margin)
    }

    private func select(_ id: String?) {
        do {
            try check()
            apply(target, id, directory)
            dismiss()
        } catch { problem = CalendarSyncPolicy.changed.message }
    }

    private func create() {
        guard !writing, !sync.busy, !uncertain, let accountID else { return }
        writing = true
        problem = nil
        Task { @MainActor in
            defer { writing = false }
            var submitted = false
            do {
                try check()
                let fresh = try CalendarWriteDirectory(CalendarBusyFeed.sources())
                guard fresh.accounts == directory.accounts, fresh.targets == directory.targets
                else { throw CalendarSyncPolicy.changed }
                let checked = try fresh.checkedName(name, accountID: accountID)
                submitted = true
                let id = try await sync.createCalendar(name: checked, accountID: accountID)
                try check()
                let updated = try CalendarWriteDirectory(CalendarBusyFeed.sources())
                guard fresh.labels[id] == nil, updated.labels[id] != nil,
                      updated.targets.filter({ $0.id != id }) == fresh.targets
                else { throw CalendarSyncPolicy.changed }
                apply(target, id, updated)
                dismiss()
            } catch {
                uncertain = submitted
                problem = submitted ? UI.verify : (error as? Problem)?.message ?? CalendarSyncPolicy.changed.message
                CalendarSyncPolicy.log.warning("Calendar creation stopped, submitted=\(submitted, privacy: .public)")
            }
        }
    }
}
