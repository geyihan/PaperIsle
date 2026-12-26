import SwiftUI
import IsleCore

enum PlanChoiceLayout {
    static let rowHeight: CGFloat = 36
    static let footerHeight: CGFloat = 56
    static let searchHint = "搜索名称或完整路径"
    static let maxQueryBytes = PlannerLayout.filterLimit * MemoryLayout<Unicode.Scalar>.size
    static let invalidSearch = "请使用不超过 \(PlannerLayout.filterLimit) 字的单行关键词。"
    static let tagHint = "空分组仅在快捷栏隐藏，仍可从「\(PlannerLayout.tagChooser)」选择。单独隐藏的标签不参与筛选，不影响任务和统计。"
    static let emptyTags = "刷新 OmniFocus 或为本地任务添加标签后，可在这里管理。"
    static let parentHint = "折叠后按父标签筛选，包含所有可见子标签。展开后恢复原置顶顺序。"

    static func valid(_ query: String) -> Bool {
        query.utf8.count <= maxQueryBytes && query.count <= PlannerLayout.filterLimit &&
            query.rangeOfCharacter(from: PlanPolicy.singleLine) == nil
    }
}

struct PlanChoiceSearch: View {
    @Binding var text: String
    var prompt = PlanChoiceLayout.searchHint

    var body: some View {
        HStack(spacing: MistLayout.gap) {
            Image(systemName: "magnifyingglass").foregroundStyle(Ink.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .accessibilityLabel(prompt)
            if !text.isEmpty {
                IconButton("xmark.circle.fill", "清除搜索") { text = "" }
            }
        }
        .padding(.leading, MistLayout.interval)
        .frame(height: PlannerLayout.stripHeight)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ControlLayout.radius)
                .strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
        }
    }
}

struct PlanChoiceList<Content: View>: View {
    let valid: Bool
    let empty: Bool
    let hint: String
    @ViewBuilder let rows: () -> Content

    var body: some View {
        Group {
            if !valid {
                BlankState(symbol: "exclamationmark.circle", title: "搜索条件无效", detail: PlanChoiceLayout.invalidSearch)
            } else if empty {
                BlankState(symbol: "magnifyingglass", title: "没有匹配项", detail: hint)
            } else {
                ScrollView {
                    LazyVStack(spacing: MistLayout.compact) { rows() }
                        .padding(.horizontal, PlannerLayout.gap)
                        .padding(.vertical, MistLayout.gap)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.paper)
    }
}

struct PlanGroupChooser: View {
    private let group: PlanGroup
    private let buckets: [PlanBucket]
    @Binding private var selected: Set<String>
    @UIState private var draft: Set<String>
    @UIState private var query = ""
    @Environment(\.dismiss) private var dismiss

    init(group: PlanGroup, buckets: [PlanBucket], selected: Binding<Set<String>>) {
        self.group = group
        self.buckets = buckets
        _selected = selected
        _draft = SwiftUI.State(initialValue: selected.wrappedValue.intersection(buckets.map(\.id)))
    }

    var body: some View {
        let valid = PlanChoiceLayout.valid(query)
        let term = valid ? query.clean : ""
        let matches = term.isEmpty ? buckets : buckets.filter { $0.displayPath.localizedCaseInsensitiveContains(term) }
        VStack(spacing: .zero) {
            VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                HStack {
                    Text("选择\(group.label)").font(.title3.weight(.semibold))
                    Spacer()
                    Text("已选 \(draft.count) 项").monospacedDigit().foregroundStyle(Ink.secondary)
                }
                HStack(spacing: MistLayout.interval) {
                    PlanChoiceSearch(text: $query)
                    Button("全选结果") { draft.formUnion(matches.map(\.id)) }
                        .disabled(!valid || matches.isEmpty)
                    Button("清除选择") { draft.removeAll() }.disabled(draft.isEmpty)
                }
            }.padding(PlannerLayout.margin)
            Divider()
            PlanChoiceList(valid: valid, empty: matches.isEmpty, hint: term.isEmpty ? "当前范围内没有可选项。" : "可搜索名称或上级路径。") {
                ForEach(matches) { bucket in row(bucket) }
            }
            Divider()
            HStack(spacing: MistLayout.interval) {
                Text("多选时匹配任一项，相同任务只计一次。清空选择显示全部。")
                    .font(.callout).foregroundStyle(Ink.secondary)
                Spacer(minLength: .zero)
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确定") {
                    selected = draft
                    dismiss()
                }.keyboardShortcut(.defaultAction).mistPrimaryAction()
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: PlanChoiceLayout.footerHeight)
        }
        .frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private func row(_ bucket: PlanBucket) -> some View {
        let chosen = draft.contains(bucket.id)
        return Toggle(isOn: Binding(get: { draft.contains(bucket.id) }, set: { value in
            if value { draft.insert(bucket.id) } else { draft.remove(bucket.id) }
        })) {
            HStack(spacing: MistLayout.gap) {
                if bucket.pinned {
                    Image(systemName: "pin.fill").foregroundStyle(Ink.accent).accessibilityLabel("已置顶")
                }
                Text(verbatim: bucket.displayPath).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(bucket.count) 项").font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
            }.contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, MistLayout.interval)
        .frame(height: PlanChoiceLayout.rowHeight)
        .background(chosen ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .help(bucket.displayPath)
    }
}

struct PlanTagSettings: View {
    private enum Section: String, CaseIterable { case tags = "标签", parents = "父标签" }
    @ObservedObject private var store: PlanStore
    private let tree: PlanTagTree
    @UIState private var draft: PlanPreferences
    @UIState private var openingGeneration: UUID
    @UIState private var section: Section = .tags
    @UIState private var query = ""
    @UIState private var problem: String?
    @Environment(\.dismiss) private var dismiss

    init(store: PlanStore, tree: PlanTagTree) {
        self.store = store
        self.tree = tree
        _draft = SwiftUI.State(initialValue: store.preferences)
        _openingGeneration = SwiftUI.State(initialValue: store.generation)
    }

    var body: some View {
        VStack(spacing: .zero) {
            VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                HStack {
                    Text("标签显示设置").font(.title3.weight(.semibold))
                    Spacer()
                    Toggle("隐藏当前范围内没有任务的分组", isOn: $draft.hideEmpty)
                        .toggleStyle(.checkbox).font(.callout)
                }
                HStack(spacing: MistLayout.interval) {
                    PlanChoiceSearch(text: $query)
                    Picker("设置对象", selection: $section) {
                        ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                Text(section == .tags ? PlanChoiceLayout.tagHint : PlanChoiceLayout.parentHint)
                    .font(.callout).foregroundStyle(Ink.secondary)
            }.padding(PlannerLayout.margin)
            Divider()
            choices
            Divider()
            HStack(spacing: MistLayout.interval) {
                Button("恢复默认") {
                    draft = PlanPreferences(group: draft.group, savedCustomers: draft.savedCustomers,
                                            workRules: draft.workRules,
                                            capacitySettings: draft.capacitySettings,
                                            weeklyFocus: draft.weeklyFocus,
                                            collapseDaySummary: draft.collapseDaySummary)
                    problem = nil
                }.help("恢复显示全部标签，清空置顶、隐藏和折叠设置，包括已失效的标签。按当前分组方式显示。")
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.red).lineLimit(2).help(problem)
                } else {
                    Text("置顶 \(draft.pinned.count) · 隐藏 \(draft.hidden.count) · 折叠 \(draft.collapsed.count)")
                        .font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存", action: save).keyboardShortcut(.defaultAction).mistPrimaryAction()
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: PlanChoiceLayout.footerHeight)
        }
        .frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary)
        .onChange(of: draft) { _, _ in problem = nil }
    }

    @ViewBuilder private var choices: some View {
        let valid = PlanChoiceLayout.valid(query)
        let term = valid ? query.clean : ""
        switch section {
        case .tags:
            let tags = term.isEmpty ? tree.tags : tree.tags.filter { $0.fullName.localizedCaseInsensitiveContains(term) }
            PlanChoiceList(valid: valid, empty: tags.isEmpty, hint: term.isEmpty ? PlanChoiceLayout.emptyTags : "可搜索标签名称或上级路径。") {
                ForEach(tags) { tag in tagRow(tag) }
            }
        case .parents:
            let parents = term.isEmpty ? tree.branches : tree.branches.filter { root in
                root.children.contains { $0.fullName.localizedCaseInsensitiveContains(term) }
            }
            PlanChoiceList(valid: valid, empty: parents.isEmpty, hint: term.isEmpty ? "有子标签时可在这里折叠。" : "可搜索父标签或任一子标签的名称。") {
                ForEach(parents) { parent in parentRow(parent) }
            }
        }
    }

    private func tagRow(_ tag: PlanFacet) -> some View {
        HStack(spacing: PlannerLayout.gap) {
            Text(verbatim: tag.fullName).lineLimit(1).truncationMode(.middle).help(tag.fullName)
                .foregroundStyle(draft.hidden.contains(tag.id) ? Ink.secondary : Ink.primary)
            Spacer()
            if let branch = tree.parent[tag.id], draft.collapsed.contains(branch) {
                Text("已折叠").font(.caption).foregroundStyle(Ink.secondary)
            }
            Toggle("置顶", isOn: Binding(get: { draft.pinned.contains(tag.id) }, set: { value in
                draft.pinned.removeAll { $0 == tag.id }
                if value {
                    draft.hidden.remove(tag.id)
                    draft.pinned.append(tag.id)
                }
            })).fixedSize()
            Toggle("隐藏", isOn: Binding(get: { draft.hidden.contains(tag.id) }, set: { value in
                if value {
                    draft.pinned.removeAll { $0 == tag.id }
                    draft.hidden.insert(tag.id)
                } else { draft.hidden.remove(tag.id) }
            })).fixedSize()
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, MistLayout.interval)
        .frame(height: PlanChoiceLayout.rowHeight)
    }

    private func parentRow(_ parent: PlanTagTree.Root) -> some View {
        HStack(spacing: PlannerLayout.gap) {
            Text(verbatim: parent.label).lineLimit(1).truncationMode(.middle).help(parent.label)
            Spacer()
            Text("含 \(parent.children.count) 个标签").font(.callout).foregroundStyle(Ink.secondary)
            Toggle("折叠", isOn: Binding(get: { draft.collapsed.contains(parent.id) }, set: { value in
                if value { draft.collapsed.insert(parent.id) } else { draft.collapsed.remove(parent.id) }
            })).toggleStyle(.checkbox).fixedSize()
        }
        .padding(.horizontal, MistLayout.interval)
        .frame(height: PlanChoiceLayout.rowHeight)
    }

    private func save() {
        do {
            guard openingGeneration == store.generation else { throw PlanArchivePolicy.stale }
            try store.configure(draft)
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
