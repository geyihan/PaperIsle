import Foundation
import SwiftUI
import IsleCore

struct ReportLayoutPicker: View {
    let home: URL
    let audience: DeliveryDraft.Audience
    @Binding var layout: ReportLayout?

    @UIState private var storedLayouts: [ReportLayout] = []
    @UIState private var loadError: String?
    @UIState private var isManaging = false

    private var audiencePresets: [ReportLayout] {
        ReportLayout.presets.filter { $0.audience == audience }
    }

    private var audienceCustomLayouts: [ReportLayout] {
        storedLayouts.filter { $0.audience == audience }
    }

    private var currentTitle: String {
        layout?.name ?? Copy.original
    }

    var body: some View {
        Menu {
            menuItem(title: Copy.original, selected: layout == nil) {
                layout = nil
            }
            if !audiencePresets.isEmpty {
                Section(Copy.presetSection) {
                    ForEach(audiencePresets) { preset in
                        menuItem(title: preset.name, selected: layout?.matchesPreset(preset) == true) {
                            layout = preset
                        }
                    }
                }
            }
            if !audienceCustomLayouts.isEmpty {
                Section(Copy.customSection) {
                    ForEach(audienceCustomLayouts) { custom in
                        menuItem(title: custom.name, selected: layout == custom) {
                            layout = custom
                        }
                    }
                }
            }
            if let loadError {
                Divider()
                Button("\(Copy.loadFailedPrefix)\(loadError)") {}
                    .disabled(true)
            }
            Divider()
            Button(Copy.manageAction) {
                isManaging = true
            }
        } label: {
            HStack(spacing: Metrics.menuLabelSpacing) {
                Image(systemName: Symbols.menu)
                Text(currentTitle)
                    .lineLimit(Metrics.singleLineLimit)
                    .truncationMode(.tail)
            }
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: Metrics.menuMaxWidth)
        .task(id: home) {
            reloadLayouts()
        }
        .sheet(isPresented: $isManaging) {
            ReportLayoutManagerSheet(
                home: home,
                audience: audience,
                layout: $layout,
                storedLayouts: $storedLayouts
            )
        }
    }

    @ViewBuilder
    private func menuItem(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: Symbols.selected)
            } else {
                Text(title)
            }
        }
    }

    private func reloadLayouts() {
        do {
            storedLayouts = try ReportLayoutStore(home: home).read()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }
}

private struct ReportLayoutManagerSheet: View {
    private enum Selection: Equatable {
        case preset(ReportLayout.ID)
        case custom(ReportLayout.ID)
        case newDraft
    }

    private enum Pending {
        case preset(ReportLayout)
        case custom(ReportLayout)
        case newDraft
        case close
    }

    private enum UnsavedCopy {
        static let confirmTitle = "放弃未保存的模板修改？"
        static let confirmMessage = "继续操作将丢失当前模板中尚未保存的文字和章节调整。"
        static let discardAction = "放弃修改"
        static let keepEditingAction = "继续编辑"
    }

    private struct Draft: Equatable {
        var id = UUID()
        var name = ""
        var title = ""
        var blocks: [ReportLayout.Block] = []

        init(id: UUID = UUID(), name: String = "", title: String = "", blocks: [ReportLayout.Block] = []) {
            self.id = id
            self.name = name
            self.title = title
            self.blocks = blocks
        }

        init(from layout: ReportLayout) {
            self.id = layout.id
            self.name = layout.name
            self.title = layout.title
            self.blocks = layout.blocks
        }

        func makeLayout(audience: DeliveryDraft.Audience, revision: UUID = UUID()) -> ReportLayout {
            ReportLayout(id: id, revision: revision, name: name, title: title, audience: audience, blocks: blocks)
        }
    }

    let home: URL
    let audience: DeliveryDraft.Audience
    @Binding var layout: ReportLayout?
    @Binding var storedLayouts: [ReportLayout]

    @Environment(\.dismiss) private var dismiss
    @UIState private var selection: Selection = .newDraft
    @UIState private var draft = Draft()
    @UIState private var errorMessage: String?
    @UIState private var pendingDelete: ReportLayout?
    @UIState private var pendingAction: Pending?
    @UIState private var isPreviewExpanded = false

    private var audiencePresets: [ReportLayout] {
        ReportLayout.presets.filter { $0.audience == audience }
    }

    private var audienceCustomLayouts: [ReportLayout] {
        storedLayouts.filter { $0.audience == audience }
    }

    private var allowedFields: [ReportLayout.Field] {
        ReportLayout.Field.allCases.filter { audience == .team || $0.external }
    }

    private var availableFields: [ReportLayout.Field] {
        let used = Set(draft.blocks.map(\.field))
        return allowedFields.filter { !used.contains($0) }
    }

    private var isReadOnly: Bool {
        if case .preset = selection { return true }
        return false
    }

    private var selectedCustom: ReportLayout? {
        guard case let .custom(id) = selection else { return nil }
        return audienceCustomLayouts.first { $0.id == id }
    }

    private var isDraftNonEmpty: Bool {
        !draft.name.isEmpty || !draft.title.isEmpty || !draft.blocks.isEmpty
    }

    private var hasUnsavedChanges: Bool {
        switch selection {
        case .preset:
            return false
        case .custom:
            guard let selectedCustom else {
                return isDraftNonEmpty
            }
            return draft != Draft(from: selectedCustom)
        case .newDraft:
            return isDraftNonEmpty
        }
    }

    private var deleteConfirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { isPresented in
                if !isPresented { pendingDelete = nil }
            }
        )
    }

    private var discardConfirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingAction != nil },
            set: { isPresented in
                if !isPresented { pendingAction = nil }
            }
        )
    }

    private func isNoOp(_ action: Pending) -> Bool {
        switch action {
        case let .preset(preset):
            return selection == .preset(preset.id)
        case let .custom(custom):
            return selection == .custom(custom.id)
        case .newDraft, .close:
            return false
        }
    }

    private func requestAction(_ action: Pending) {
        guard !isNoOp(action) else { return }
        if hasUnsavedChanges {
            pendingAction = action
        } else {
            perform(action)
        }
    }

    private func perform(_ action: Pending) {
        pendingAction = nil
        switch action {
        case let .preset(preset):
            selectPreset(preset)
        case let .custom(custom):
            selectCustom(custom)
        case .newDraft:
            startNewDraft()
        case .close:
            dismiss()
        }
    }

    var body: some View {
        VStack(spacing: Metrics.zero) {
            headerBar
            Divider()
            if let errorMessage {
                errorBanner(errorMessage)
                Divider()
            }
            ViewThatFits(in: .horizontal) {
                wideContent
                compactContent
            }
        }
        .frame(minWidth: Metrics.sheetMinWidth, minHeight: Metrics.sheetMinHeight)
        .task {
            reload(preferringInitialSelection: true)
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .confirmationDialog(
            Copy.deleteConfirmTitle,
            isPresented: deleteConfirmationBinding,
            presenting: pendingDelete
        ) { target in
            Button(Copy.deleteAction, role: .destructive) {
                deleteCustom(target)
            }
            Button(Copy.cancelAction, role: .cancel) {
                pendingDelete = nil
            }
        } message: { target in
            Text(Copy.deleteConfirmMessage(name: target.name))
        }
        .confirmationDialog(
            UnsavedCopy.confirmTitle,
            isPresented: discardConfirmationBinding,
            presenting: pendingAction
        ) { action in
            Button(UnsavedCopy.discardAction, role: .destructive) {
                perform(action)
            }
            Button(UnsavedCopy.keepEditingAction, role: .cancel) {
                pendingAction = nil
            }
        } message: { _ in
            Text(UnsavedCopy.confirmMessage)
        }
    }

    private var headerBar: some View {
        HStack(spacing: Metrics.itemSpacing) {
            Text(Copy.managerTitle)
                .font(.headline)
            Spacer()
            Button(Copy.newAction) {
                requestAction(.newDraft)
            }
            Button(Copy.closeAction) {
                requestAction(.close)
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(Metrics.barPadding)
    }

    private var wideContent: some View {
        HStack(spacing: Metrics.zero) {
            sidebarPane
                .frame(width: Metrics.sidebarWidth)
            Divider()
            editorPane(showInlinePreview: false)
                .frame(minWidth: Metrics.editorMinWidth, maxWidth: .infinity)
            Divider()
            previewPane
                .frame(width: Metrics.previewWidth)
        }
        .frame(minWidth: Metrics.wideLayoutMinWidth, idealWidth: Metrics.wideLayoutMinWidth, maxWidth: .infinity)
    }

    private var compactContent: some View {
        HStack(spacing: Metrics.zero) {
            sidebarPane
                .frame(width: Metrics.sidebarWidth)
            Divider()
            editorPane(showInlinePreview: true)
                .frame(minWidth: Metrics.editorMinWidth, maxWidth: .infinity)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: Metrics.itemSpacing) {
            Image(systemName: Symbols.warning)
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .textSelection(.enabled)
            Spacer()
            Button {
                errorMessage = nil
            } label: {
                Image(systemName: Symbols.dismissError)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Metrics.barPadding)
        .padding(.vertical, Metrics.compactPadding)
        .background(Color.red.opacity(Metrics.errorBackgroundOpacity))
    }

    private var sidebarPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if selection == .newDraft {
                    sidebarSection(title: Copy.draftSection) {
                        sidebarRow(title: draftTitleForSidebar, isSelected: true) {}
                    }
                }
                if !audiencePresets.isEmpty {
                    sidebarSection(title: Copy.presetSection) {
                        ForEach(audiencePresets) { preset in
                            sidebarRow(title: preset.name, isSelected: selection == .preset(preset.id)) {
                                requestAction(.preset(preset))
                            }
                        }
                    }
                }
                sidebarSection(title: Copy.customSection) {
                    if audienceCustomLayouts.isEmpty {
                        Text(Copy.emptyCustomList)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Metrics.compactPadding)
                    } else {
                        ForEach(audienceCustomLayouts) { custom in
                            sidebarRow(title: custom.name, isSelected: selection == .custom(custom.id)) {
                                requestAction(.custom(custom))
                            }
                        }
                    }
                }
            }
            .padding(Metrics.panePadding)
        }
    }

    private var draftTitleForSidebar: String {
        let trimmed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Copy.unsavedDraftName : trimmed
    }

    private func sidebarSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Metrics.tinySpacing) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Metrics.compactPadding)
            content()
        }
    }

    private func sidebarRow(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .lineLimit(Metrics.singleLineLimit)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Metrics.compactPadding)
                .padding(.vertical, Metrics.rowVerticalPadding)
                .background(
                    RoundedRectangle(cornerRadius: Metrics.cornerRadius)
                        .fill(isSelected ? Color.accentColor.opacity(Metrics.selectionOpacity) : .clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func editorPane(showInlinePreview: Bool) -> some View {
        VStack(spacing: Metrics.zero) {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                    editorModeBanner
                    VStack(alignment: .leading, spacing: Metrics.itemSpacing) {
                        labeledField(ReportLayout.Labels.name) {
                            TextField(ReportLayout.Labels.name, text: $draft.name)
                                .textFieldStyle(.roundedBorder)
                        }
                        labeledField(ReportLayout.Labels.title) {
                            TextField(ReportLayout.Labels.title, text: $draft.title)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    .disabled(isReadOnly)

                    Divider()

                    HStack {
                        Text(Copy.blocksSection)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Menu(Copy.addBlockAction) {
                            ForEach(availableFields, id: \.self) { field in
                                Button(field.label) {
                                    addBlock(field: field)
                                }
                            }
                        }
                        .disabled(isReadOnly || availableFields.isEmpty)
                    }

                    if draft.blocks.isEmpty {
                        Text(Copy.emptyBlocksHint)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, Metrics.compactPadding)
                    } else {
                        VStack(spacing: Metrics.itemSpacing) {
                            ForEach(Array(draft.blocks.enumerated()), id: \.element.field) { index, block in
                                blockEditorRow(index: index, block: block)
                            }
                        }
                        .disabled(isReadOnly)
                    }
                }
                .padding(Metrics.panePadding)
            }
            if showInlinePreview {
                Divider()
                compactPreviewSection
            }
            Divider()
            editorFooter
        }
    }

    private var editorModeBanner: some View {
        let badgeText: String = switch selection {
        case .preset: Copy.presetReadOnlyHint
        case .custom: Copy.customModeHint
        case .newDraft: Copy.newDraftModeHint
        }
        return Text(badgeText)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Metrics.tinySpacing) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func blockEditorRow(index: Int, block: ReportLayout.Block) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: Metrics.itemSpacing) {
                HStack(spacing: Metrics.tinySpacing) {
                    Text(block.field.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !isReadOnly {
                        Button {
                            moveBlock(at: index, offset: Metrics.moveUpOffset)
                        } label: {
                            Image(systemName: Symbols.moveUp)
                        }
                        .disabled(index == 0)
                        Button {
                            moveBlock(at: index, offset: Metrics.moveDownOffset)
                        } label: {
                            Image(systemName: Symbols.moveDown)
                        }
                        .disabled(index == draft.blocks.count - 1)
                        Button(role: .destructive) {
                            removeBlock(at: index)
                        } label: {
                            Image(systemName: Symbols.removeBlock)
                        }
                    }
                }
                TextField(ReportLayout.Labels.heading, text: blockBinding(for: block.field, keyPath: \.heading))
                    .textFieldStyle(.roundedBorder)
                TextField(
                    ReportLayout.Labels.note,
                    text: blockBinding(for: block.field, keyPath: \.note),
                    axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .lineLimit(Metrics.noteMinLines...Metrics.noteMaxLines)
            }
        }
    }

    private var editorFooter: some View {
        HStack(spacing: Metrics.itemSpacing) {
            if isReadOnly {
                Spacer()
                Button(Copy.duplicatePresetAction) {
                    duplicateCurrent()
                }
                .buttonStyle(.borderedProminent)
            } else {
                if let current = selectedCustom {
                    Button(Copy.deleteAction, role: .destructive) {
                        pendingDelete = current
                    }
                    Button(Copy.duplicateAction) {
                        duplicateCurrent()
                    }
                }
                Spacer()
                Button(Copy.saveAndUseAction) {
                    saveAndUse()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Metrics.barPadding)
    }

    private var previewPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                Text(Copy.previewTitle)
                    .font(.subheadline.weight(.semibold))
                previewCard
            }
            .padding(Metrics.panePadding)
        }
    }

    private var compactPreviewSection: some View {
        DisclosureGroup(Copy.previewTitle, isExpanded: $isPreviewExpanded) {
            ScrollView {
                previewCard
                    .padding(.top, Metrics.compactPadding)
            }
            .frame(maxHeight: Metrics.compactPreviewMaxHeight)
        }
        .padding(.horizontal, Metrics.panePadding)
        .padding(.vertical, Metrics.compactPadding)
    }

    private var previewCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: Metrics.itemSpacing) {
                Text(previewReportTitle)
                    .font(.title3.weight(.semibold))
                if !trimmedDraftName.isEmpty {
                    Text(trimmedDraftName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Divider()
                if draft.blocks.isEmpty {
                    Text(Copy.emptyPreviewHint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(draft.blocks, id: \.field) { block in
                        previewBlockView(block)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var trimmedDraftName: String {
        draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var previewReportTitle: String {
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Copy.untitledPreview : trimmed
    }

    private func previewBlockView(_ block: ReportLayout.Block) -> some View {
        let heading = block.heading.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = block.note.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: Metrics.tinySpacing) {
            Text(heading.isEmpty ? block.field.label : heading)
                .font(.subheadline.weight(.semibold))
            if !note.isEmpty {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(block.field.samplePreview)
                .font(.callout)
        }
        .padding(.bottom, Metrics.tinySpacing)
    }

    private func blockBinding(
        for field: ReportLayout.Field,
        keyPath: WritableKeyPath<ReportLayout.Block, String>
    ) -> Binding<String> {
        Binding(
            get: {
                draft.blocks.first(where: { $0.field == field })?[keyPath: keyPath] ?? ""
            },
            set: { newValue in
                guard let index = draft.blocks.firstIndex(where: { $0.field == field }) else { return }
                draft.blocks[index][keyPath: keyPath] = newValue
            }
        )
    }

    private func reload(preferringInitialSelection: Bool) {
        do {
            storedLayouts = try ReportLayoutStore(home: home).read()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        if preferringInitialSelection {
            selectInitialItem(clearError: false)
        }
    }

    private func selectInitialItem(clearError: Bool = true) {
        if let current = layout {
            if let custom = audienceCustomLayouts.first(where: { $0.id == current.id }) {
                selectCustom(custom, clearError: clearError)
                return
            }
            if let preset = audiencePresets.first(where: { current.matchesPreset($0) }) {
                selectPreset(preset, clearError: clearError)
                return
            }
        }
        selectFallbackItem(clearError: clearError)
    }

    private func selectFallbackItem(clearError: Bool = true) {
        if let custom = audienceCustomLayouts.first {
            selectCustom(custom, clearError: clearError)
        } else if let preset = audiencePresets.first {
            selectPreset(preset, clearError: clearError)
        } else {
            startNewDraft(clearError: clearError)
        }
    }

    private func selectPreset(_ preset: ReportLayout, clearError: Bool = true) {
        selection = .preset(preset.id)
        draft = Draft(from: preset)
        if clearError {
            errorMessage = nil
        }
    }

    private func selectCustom(_ custom: ReportLayout, clearError: Bool = true) {
        selection = .custom(custom.id)
        draft = Draft(from: custom)
        if clearError {
            errorMessage = nil
        }
    }

    private func startNewDraft(clearError: Bool = true) {
        selection = .newDraft
        draft = Draft()
        if clearError {
            errorMessage = nil
        }
    }

    private func duplicateCurrent() {
        let allowedBlocks = draft.blocks.filter { allowedFields.contains($0.field) }
        draft = Draft(
            id: UUID(),
            name: uniqueCopyName(from: draft.name),
            title: draft.title,
            blocks: allowedBlocks
        )
        selection = .newDraft
        errorMessage = nil
    }

    private func uniqueCopyName(from sourceName: String) -> String {
        let trimmed = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? Copy.defaultCopyBase : trimmed
        let existingNames = Set(audienceCustomLayouts.map(\.name))
        let firstCandidate = "\(base) \(Copy.copySuffix)"
        if !existingNames.contains(firstCandidate) {
            return firstCandidate
        }
        var index = Metrics.copyStartIndex
        while existingNames.contains("\(firstCandidate) \(index)") {
            index += 1
        }
        return "\(firstCandidate) \(index)"
    }

    private func addBlock(field: ReportLayout.Field) {
        guard allowedFields.contains(field),
              !draft.blocks.contains(where: { $0.field == field }) else { return }
        draft.blocks.append(ReportLayout.Block(field: field, heading: field.label))
    }

    private func moveBlock(at index: Int, offset: Int) {
        let target = index + offset
        guard draft.blocks.indices.contains(index),
              draft.blocks.indices.contains(target) else { return }
        draft.blocks.swapAt(index, target)
    }

    private func removeBlock(at index: Int) {
        guard draft.blocks.indices.contains(index) else { return }
        draft.blocks.remove(at: index)
    }

    private func saveAndUse() {
        guard !isReadOnly else { return }
        let candidate = draft.makeLayout(audience: audience, revision: UUID())
        do {
            try candidate.validate()
            let updated: [ReportLayout]
            if case .custom = selection,
               storedLayouts.contains(where: { $0.id == candidate.id }) {
                updated = storedLayouts.map { $0.id == candidate.id ? candidate : $0 }
            } else {
                updated = storedLayouts + [candidate]
            }
            try ReportLayoutStore(home: home).write(updated, replacing: storedLayouts)
            storedLayouts = updated
            layout = candidate
            errorMessage = nil
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteCustom(_ target: ReportLayout) {
        do {
            let updated = storedLayouts.filter { $0.id != target.id }
            try ReportLayoutStore(home: home).write(updated, replacing: storedLayouts)
            storedLayouts = updated
            pendingDelete = nil
            errorMessage = nil
            selectFallbackItem()
        } catch {
            pendingDelete = nil
            errorMessage = error.localizedDescription
        }
    }
}

private extension ReportLayout.Field {
    var samplePreview: String {
        switch self {
        case .overview: Sample.overview
        case .summary: Sample.summary
        case .results: Sample.results
        case .overdue: Sample.overdue
        case .next: Sample.next
        case .materials: Sample.materials
        case .trend: Sample.trend
        case .moves: Sample.moves
        case .notes: Sample.notes
        }
    }
}

private enum Copy {
    static let original = "原版"
    static let presetSection = "内置模板"
    static let customSection = "自定义模板"
    static let draftSection = "草稿"
    static let manageAction = "管理模板…"
    static let managerTitle = "管理报告模板"
    static let newAction = "新建"
    static let closeAction = "关闭"
    static let duplicateAction = "复制"
    static let duplicatePresetAction = "复制为自定义"
    static let saveAndUseAction = "保存并使用"
    static let deleteAction = "删除"
    static let cancelAction = "取消"
    static let deleteConfirmTitle = "确认删除模板"
    static let blocksSection = "章节设置"
    static let addBlockAction = "添加章节"
    static let emptyCustomList = "暂无自定义模板"
    static let emptyBlocksHint = "暂未添加章节，请点击上方“添加章节”选择。"
    static let presetReadOnlyHint = "内置模板不可修改，可复制为自定义模板后编辑。"
    static let customModeHint = "正在编辑自定义模板"
    static let newDraftModeHint = "正在新建自定义模板"
    static let unsavedDraftName = "未命名模板"
    static let previewTitle = "预览示例"
    static let untitledPreview = "未填写报告标题"
    static let emptyPreviewHint = "添加章节后，这里会显示预览效果。"
    static let defaultCopyBase = "模板"
    static let copySuffix = "副本"
    static let loadFailedPrefix = "读取失败："

    static func deleteConfirmMessage(name: String) -> String {
        "确定要删除自定义模板“\(name)”吗？此操作无法撤销。"
    }
}

private enum Sample {
    static let overview = "本期推进 6 项重点工作，整体进度平稳。"
    static let summary = "各项工作按计划推进，核心交付已完成阶段性确认。"
    static let results = "已完成主要成果整理与核对，并形成阶段汇报文档。"
    static let overdue = "目前有 1 项逾期事项正在跟进，预计本周内收口。"
    static let next = "下一阶段将完成最终复核，并同步安排对外沟通。"
    static let materials = "已整理本阶段汇报材料与相关附件，便于查阅留档。"
    static let trend = "近四周完成率稳步提升，延期事项较上期有所减少。"
    static let moves = "本期新增 2 项待办，另有 1 项计划时间调整至下周。"
    static let notes = "需跨团队配合的事项已同步确认，具体见附注说明。"
}

private enum Symbols {
    static let menu = "doc.text.magnifyingglass"
    static let selected = "checkmark"
    static let warning = "exclamationmark.triangle.fill"
    static let dismissError = "xmark.circle.fill"
    static let moveUp = "arrow.up"
    static let moveDown = "arrow.down"
    static let removeBlock = "trash"
}

private enum Metrics {
    static let zero: CGFloat = 0
    static let singleLineLimit = 1
    static let noteMinLines = 2
    static let noteMaxLines = 4
    static let copyStartIndex = 2
    static let moveUpOffset = -1
    static let moveDownOffset = 1
    static let menuLabelSpacing: CGFloat = 4
    static let menuMaxWidth: CGFloat = 180
    static let tinySpacing: CGFloat = 4
    static let itemSpacing: CGFloat = 8
    static let sectionSpacing: CGFloat = 14
    static let compactPadding: CGFloat = 8
    static let rowVerticalPadding: CGFloat = 6
    static let barPadding: CGFloat = 12
    static let panePadding: CGFloat = 14
    static let cornerRadius: CGFloat = 6
    static let selectionOpacity: Double = 0.16
    static let errorBackgroundOpacity: Double = 0.1
    static let sidebarWidth: CGFloat = 190
    static let editorMinWidth: CGFloat = 350
    static let previewWidth: CGFloat = 300
    static let compactPreviewMaxHeight: CGFloat = 200
    static let wideLayoutMinWidth: CGFloat = 860
    static let sheetMinWidth: CGFloat = 560
    static let sheetMinHeight: CGFloat = 560
}
