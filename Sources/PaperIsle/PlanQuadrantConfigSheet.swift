import SwiftUI
import IsleCore

private struct QuadrantTagPicker: View {
    let title: String
    let choices: [PlanFacet]
    let selected: String?
    let directory: PlanQuadrantDirectory
    let change: (String?) -> Void
    @UIState private var open = false

    var body: some View {
        let value = selected.flatMap { directory.byID[$0] }
        HStack {
            Button { open = true } label: {
                HStack {
                    Text(value?.fullName ?? (selected == nil ? "选择标签" : "标签已失效"))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }.accessibilityLabel(title).accessibilityValue(value?.fullName ?? "未绑定")
                .popover(isPresented: $open) {
                    OmniFacetPopover(options: choices, selected: Binding(
                        get: { selected.map { [$0] } ?? [] },
                        set: { change($0.first); open = false }),
                        single: true, limit: TaskFacetSelection.projectLimit, close: { open = false },
                        filters: .init(all: "解除绑定", unassigned: nil, onlyUnassigned: false, selectUnassigned: {}),
                        source: .todayTags)
                }
            if let selected {
                if let reason = directory.issue(selected) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(reason)
                }
                IconButton("xmark.circle", "解除绑定") { change(nil) }
            }
        }
    }
}

private struct QuadrantImportantTagPicker: View {
    let choices: [PlanFacet]
    let selected: [String]
    let change: ([String]) -> Void
    @UIState private var open = false

    var body: some View {
        let names = choices.filter { selected.contains($0.id) }.map(\.name)
        let missing = selected.filter { id in !choices.contains(where: { $0.id == id }) }
        let value = if missing.isEmpty {
            names.isEmpty ? "未选择，全部按不重要" : names.joined(separator: "、")
        } else if names.isEmpty {
            "标签已失效（\(missing.count)）"
        } else {
            names.joined(separator: "、") + "、标签已失效（\(missing.count)）"
        }
        HStack {
            Text("重要性标签").frame(width: PlanQuadrantUI.choiceWidth, alignment: .leading)
            Button { open = true } label: {
                HStack {
                    Text(value)
                        .lineLimit(1).truncationMode(.tail)
                    if !missing.isEmpty { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }.accessibilityLabel("重要性标签").accessibilityValue(value)
                .popover(isPresented: $open) {
                    OmniFacetPopover(options: choices, selected: Binding(
                        get: { selected },
                        set: { change($0); open = false }),
                        single: false, limit: PlanPolicy.maxTags, close: { open = false },
                        filters: .init(all: "清除重要性标签", unassigned: nil, onlyUnassigned: false, selectUnassigned: {}),
                        source: .todayTags)
                }
        }
    }
}

private struct QuadrantRulePreviewView: View {
    let preview: PlanQuadrantRulePreview?

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap / 2) {
            Text("规则预览").font(.headline)
            if preview == nil {
                ProgressView("正在计算预览…").controlSize(.small)
            } else if let preview, preview.isValid {
                HStack {
                    ForEach(PlanQuadrant.allCases) { quadrant in
                        LabeledContent(quadrant.numeral, value: String(preview.count(for: quadrant)))
                            .foregroundStyle(quadrant.tint)
                    }
                    LabeledContent("未分级", value: String(preview.unassigned))
                }
                Text("仅统计当前已核验的计划快照，不会写回任务或刷新外部数据。")
                    .font(.callout).foregroundStyle(Ink.secondary)
            } else {
                Text("当前规则包含失效或非法配置，暂时无法预览。")
                    .font(.callout).foregroundStyle(.orange)
            }
        }
    }
}

struct PlanQuadrantConfigSheet: View {
    private typealias UI = PlanQuadrantUI
    private let input: PlanQuadrantPage.Input
    private let directory: PlanQuadrantDirectory
    private let previewContext: PlanQuadrantRulePreviewContext?
    let canBuild: Bool
    let localOnly: Bool
    let catalog: OmniCatalog?
    let save: (PlanQuadrantConfig?) throws -> Void
    let submit: (OmniTagPlan) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: PlanQuadrantConfig
    @UIState private var creating: Bool
    @UIState private var name = OmniTagPlan.defaultParent
    @UIState private var names = PlanQuadrant.allCases.map(\.title)
    @UIState private var exclusive = true
    @UIState private var preview: OmniTagPlan?
    @UIState private var busy = false
    @UIState private var issue: String?
    @UIState private var rulePreview: PlanQuadrantRulePreview?

    init(page: PlanQuadrantPage, createGroup: Bool, canBuild: Bool, catalog: OmniCatalog?,
         save: @escaping (PlanQuadrantConfig?) throws -> Void,
         submit: @escaping (OmniTagPlan) async throws -> Void) {
        self.init(input: page.input, directory: page.directory, createGroup: createGroup, canBuild: canBuild,
                  catalog: catalog, localOnly: false,
                  previewContext: page.previewContext, save: save, submit: submit)
    }

    init(input: PlanQuadrantPage.Input, directory: PlanQuadrantDirectory,
         previewContext: PlanQuadrantRulePreviewContext? = nil,
         save: @escaping (PlanQuadrantConfig?) throws -> Void) {
        self.init(input: input, directory: directory, createGroup: false, canBuild: false,
                  catalog: previewContext?.catalog, localOnly: true, previewContext: previewContext, save: save,
                  submit: { _ in throw PlanArchivePolicy.stale })
    }

    private init(input: PlanQuadrantPage.Input, directory: PlanQuadrantDirectory,
                 createGroup: Bool, canBuild: Bool, catalog: OmniCatalog?, localOnly: Bool,
                 previewContext: PlanQuadrantRulePreviewContext?,
                 save: @escaping (PlanQuadrantConfig?) throws -> Void,
                 submit: @escaping (OmniTagPlan) async throws -> Void) {
        self.input = input
        self.directory = directory
        self.previewContext = previewContext
        self.localOnly = localOnly
        self.canBuild = canBuild && !localOnly
        self.catalog = catalog
        self.save = save
        self.submit = submit
        var initial = input.config ?? directory.suggestions.first ?? .init()
        if input.config == nil {
            initial.horizon = PlanQuadrantConfig.newSetupHorizon
        }
        _draft = SwiftUI.State(initialValue: initial)
        _creating = .init(initialValue: createGroup && !localOnly)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text(creating ? "OmniFocus 四象限标签组" : UI.settings).font(.title3.weight(.semibold))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                    if let preview { confirmation(preview) }
                    else if creating { creation }
                    else { bindingForm }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(MistLayout.gap)
            }
            if let issue { Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack {
                if creating {
                    Button("返回") {
                        if preview == nil { creating = false }
                        preview = nil
                        issue = nil
                    }
                } else if input.config != nil {
                    Button("恢复默认") { commit(nil) }.help("清除绑定和视图选项，保留任务原有标签")
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if let preview {
                    Button(preview.additions == .zero && !preview.enableExclusive ? "核对并绑定" : "确认写入 OmniFocus") {
                        confirm(preview)
                    }.disabled(!canBuild).themedPrimary()
                } else if creating {
                    Button("预览变更") {
                        do {
                            preview = try OmniTagPlan(parent: name, names: names, exclusive: exclusive,
                                version: input.request.version, catalog: catalog)
                            issue = nil
                        } catch { issue = error.localizedDescription }
                    }.disabled(!canBuild).themedPrimary()
                } else {
                    Button("保存绑定") { commit(draft) }.disabled(draft.tagIDs.isEmpty).themedPrimary()
                }
            }
        }
        .padding(PlannerLayout.margin).frame(width: UI.sheet, height: UI.sheetHeight)
        .disabled(busy).interactiveDismissDisabled(busy).mistSheet().foregroundStyle(Ink.primary)
        .task(id: draft) { await updateRulePreview(draft) }
    }

    private func updateRulePreview(_ config: PlanQuadrantConfig) async {
        guard let context = previewContext else {
            rulePreview = nil
            return
        }
        let invalidTag = config.classification.importantTagIDs.contains { directory.issue($0) != nil }
        guard !invalidTag else {
            rulePreview = .empty
            return
        }
        let job = Task.detached(priority: .utility) {
            PlanQuadrantRulePreview.build(context: context, config: config)
        }
        let result = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
        guard !Task.isCancelled else { return }
        rulePreview = result
    }

    private var bindingForm: some View {
        Group {
            HStack {
                Button(UI.local) { draft = draft.replacingBindings(with: directory.defaults); issue = nil }
                if canBuild { Button(UI.newGroup) { creating = true; issue = nil } }
            }
            if localOnly {
                Text(PlannerSettingsRoute.groupHint).foregroundStyle(Ink.secondary)
            } else if !canBuild && input.request.omniEnabled {
                Text("完整刷新 OmniFocus 后可补建标签组。").foregroundStyle(Ink.secondary)
            }
            HStack {
                Text("父标签组").frame(width: UI.choiceWidth, alignment: .leading)
                QuadrantTagPicker(title: "父标签组", choices: directory.groups, selected: draft.parentTagID,
                                  directory: directory) { id in
                    if let id { draft = draft.replacingBindings(with: directory.group(id)) }
                    else { draft.parentTagID = nil }
                }
            }
            if let parent = draft.parentTagID, !directory.exclusive.contains(parent) {
                Text("未检测到互斥。多个象限标签并存时按 I 至 IV 取首项并标记冲突。")
                    .foregroundStyle(Ink.secondary).font(.callout)
            }
            ForEach(PlanQuadrant.allCases) { q in
                HStack {
                    Text(q.numeral + "  " + q.title).foregroundStyle(q.tint)
                        .frame(width: UI.choiceWidth, alignment: .leading)
                    QuadrantTagPicker(title: q.title, choices: directory.choices, selected: draft.tagIDs[q],
                                      directory: directory) { value in
                        let old = draft.tagIDs[q]
                        if let value, let other = draft.tagIDs.first(where: { $0.value == value })?.key {
                            draft.tagIDs[other] = old
                        }
                        draft.tagIDs[q] = value
                    }
                }
            }
            Text("选中已绑定的标签会交换位置。换标会移除所选父标签和其他象限标签，保留其余标签。")
                .font(.callout).foregroundStyle(Ink.secondary)
            Divider()
            HStack {
                Picker("分组", selection: $draft.groupMode) {
                    ForEach(PlanQuadrantGroupMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker(PlanQuadrantUI.defaultHorizon, selection: $draft.horizon) {
                    ForEach(PlanQuadrantHorizon.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            Picker("分类方式", selection: Binding(
                get: { draft.classification.mode },
                set: { mode in
                    draft.classification.mode = mode
                    if mode == .tags { draft.classification.importantTagIDs = [] }
                })) {
                ForEach(PlanQuadrantClassificationMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text(draft.classification.hint).font(.callout).foregroundStyle(Ink.secondary)
            if draft.classification.mode != .tags {
                QuadrantImportantTagPicker(choices: directory.choices, selected: draft.classification.importantTagIDs) {
                    draft.classification.importantTagIDs = $0
                }
                Stepper(value: $draft.classification.urgentWithinDays,
                        in: PlanQuadrantRuleConfig.urgentWindow) {
                    Text("截止日前 \(draft.classification.urgentWithinDays) 天视为紧急")
                }
            }
            QuadrantRulePreviewView(preview: rulePreview)
            HStack {
                Toggle("显示已完成", isOn: $draft.showCompleted)
                Toggle("隐藏不可用任务", isOn: $draft.hideUnavailable)
                Toggle("显示未分级", isOn: $draft.showUnassignedRail)
            }
        }
    }

    private var creation: some View {
        Group {
            Text("只检查顶层同名组及直属子标签。预览前不会访问 OmniFocus。")
                .foregroundStyle(Ink.secondary)
            LabeledContent("父标签") { TextField("父标签名称", text: $name) }
            ForEach(Array(PlanQuadrant.allCases.enumerated()), id: \.element) { index, q in
                LabeledContent(q.numeral) { TextField(q.title, text: $names[index]) }
            }
            Toggle("在支持的版本尝试启用子标签互斥", isOn: $exclusive)
            Text("已有其他子标签时保留原组设置。完成后使用回读的四个标签替换当前绑定。")
                .font(.callout).foregroundStyle(Ink.secondary)
        }
    }

    private func confirmation(_ plan: OmniTagPlan) -> some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text("将新增 \(plan.additions) 个标签，现有任务保持不变。").font(.headline)
            ForEach(Array(([plan.parent] + plan.children).enumerated()), id: \.offset) { _, node in
                LabeledContent(node.name, value: node.existing == nil ? "新增" : "复用")
            }
            if plan.wasExclusive { Text("保留现有互斥设置。") }
            else if plan.enableExclusive {
                Text("将尝试为「\(plan.parent.name)」开启子标签互斥。若不支持，纸屿仍会在换标时保留单个象限。")
            } else { Text("保留组设置，纸屿在换标时保留单个象限。") }
            Text("完成后会重新读取计划并核对标签，再替换本机四象限绑定。")
                .foregroundStyle(Ink.secondary)
        }
    }

    private func commit(_ value: PlanQuadrantConfig?) {
        do { try save(value) } catch { issue = error.localizedDescription }
    }

    private func confirm(_ value: OmniTagPlan) {
        guard !busy, canBuild else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await submit(value) } catch { issue = error.localizedDescription; preview = nil }
        }
    }
}
