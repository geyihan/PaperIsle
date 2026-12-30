import SwiftUI
import IsleCore
import IsleStorage

struct FolderSheet: View {
    let library: Library?
    let selectedIDs: Set<UUID>?
    let selectionName: String?
    let branchID: UUID?
    @UIState private var selection: Set<UUID>
    @UIState private var full: Bool
    @UIState private var legacy = false
    @UIState private var markdownNative = false
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var name = ""
    @UIState private var problem = ""
    @UIState private var running = false

    init(library: Library?, selected: UUID? = nil, selectedIDs: Set<UUID>? = nil,
         selectionName: String? = nil, branchID: UUID? = nil) {
        self.library = library
        self.selectedIDs = selectedIDs
        self.selectionName = selectionName
        self.branchID = branchID
        _full = UIState(initialValue: selected == nil && selectedIDs == nil)
        _selection = UIState(initialValue: selectedIDs ?? selected.map { [$0] } ?? [])
    }

    private var included: [Document] {
        (library?.documents ?? []).filter { full || selection.contains($0.id) }
    }

    private var emptyBranch: Bool { branchID != nil && selectedIDs?.isEmpty == true }
    private var wholeBranch: Bool { branchID != nil && selection == selectedIDs }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let library {
                let sourceName = workspace.shelves.first { $0.id == library.id }?.displayName ?? library.name
                Text("导出「\(selectionName ?? sourceName)」").font(.title2.weight(.semibold)).lineLimit(2)
                if selectedIDs == nil {
                    Picker("分享范围", selection: $full) {
                        Text("选定文档").tag(false)
                        Text("整库副本").tag(true)
                    }.navigationSegments()
                }
                if !full && !emptyBranch {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 11) {
                            ForEach(library.documents.filter { selectedIDs?.contains($0.id) ?? true }) { doc in
                                Toggle(isOn: Binding(get: { selection.contains(doc.id) }, set: { on in
                                    if on { selection.insert(doc.id) } else { selection.remove(doc.id) }
                                })) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(doc.title).lineLimit(1)
                                            if doc.folderID != nil {
                                                Text(library.folderPath(doc.folderID)).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Text("\(doc.sources.count) 份资料").foregroundStyle(.secondary)
                                    }
                                }.toggleStyle(.checkbox)
                            }
                        }.padding(.trailing, 6)
                    }.frame(height: 164)
                }
                Text("包含 \(included.count) 篇文档和 \(Set(included.flatMap(\.sources).map(\.digest)).count) 份原件。个人收藏、阅读设置和恢复副本只留在本机。")
                    .fixedSize(horizontal: false, vertical: true)
                if full {
                    Toggle("旧版兼容副本", isOn: $legacy).toggleStyle(.checkbox)
                }
                if full && legacy {
                    Text("仅支持旧容量范围内的文本和含可读文字的 PDF。保留正文和原件，移除目录、标签、属性、顺序和链接绑定。原库不变。")
                        .font(.callout).foregroundStyle(.secondary)
                } else if branchID != nil {
                    Text(wholeBranch
                         ? "以当前文件夹作为新库的顶层目录，保留所有子文件夹，包括空目录。上级目录和旁支不会导出。"
                         : "只导出勾选的文档和从当前文件夹到这些文档的目录。上级目录和空目录不会导出。")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("收件人可读取所选文档的完整原件、标签、属性、链接及导出目录的简介和维护人。")
                        .font(.callout).foregroundStyle(Ink.accent)
                } else {
                    Text(full ? "整库副本保留原库标识，适合移交或备份。" : "选定文档将生成一个独立知识库，可与原库同时挂载。")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("收件人可读取完整原件、标签、属性、链接，以及上级目录的名称、简介和维护人。私人摘录与本机快捷方式不随库导出。")
                        .font(.callout).foregroundStyle(Ink.accent)
                }
            } else {
                Text("新建知识库").font(.title2.weight(.semibold))
                TextField("知识库名称", text: $name)
                Text("在所选位置创建同名文件夹。这个文件夹可以整库分享。")
                    .foregroundStyle(.secondary)
                Toggle(LibraryLayoutPrompt.nativeOption, isOn: $markdownNative)
                Text(markdownNative ? LibraryLayoutPrompt.nativeHint : LibraryLayoutPrompt.saveHint)
                    .font(.callout).foregroundStyle(.secondary)
                Button(FolderOpeningUI.open) { workspace.browseDirectory() }
                    .buttonStyle(.link).help(FolderOpeningUI.picker)
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if running { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("选取保存位置…") { choose() }.keyboardShortcut(.defaultAction)
                    .disabled(library == nil ? name.clean.isEmpty : (!full && selection.isEmpty && !emptyBranch))
            }
        }
        .padding(24).frame(width: 492).disabled(running).interactiveDismissDisabled(running)
    }

    private func choose() {
        do {
            let folder = try (selectionName ?? library?.name ?? name).checked("知识库名称", limit: Policy.maxName)
            let sanitized = folder.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            let defaultName = sanitized.hasPrefix(".") ? "_" + sanitized : sanitized
            guard library != nil || (defaultName == folder && !folder.hasPrefix(".")) else {
                throw Problem("请选择普通文件夹名称，不含斜杠、冒号或开头的点。")
            }
            let compatible = full && legacy
            let suffix = full ? (compatible ? "兼容副本" : "副本") : (wholeBranch ? "文件夹" : "选集")
            let suggestion = library == nil ? folder : "\(defaultName) \(suffix)"
            guard let parent = FilePanels.directory("将在所选目录内生成「\(suggestion)」。如有同名内容将停止写入。", action: "保存到这里")
            else { return }
            let target = parent.appending(path: suggestion, directoryHint: .isDirectory)
            guard !FileManager.default.fileExists(atPath: target.path) else {
                throw Problem("同名文件夹已存在，请选择其他保存位置或重命名旧副本。")
            }
            guard !workspace.shelves.contains(where: {
                parent.standardizedFileURL.resolvingSymlinksInPath().path.appending("/").hasPrefix(
                    $0.library.root.standardizedFileURL.resolvingSymlinksInPath().path + "/")
            }) else { throw Problem("目标在已有知识库内，请改选其他目录。") }
            running = true
            Task {
                defer { running = false }
                do {
                    if let library {
                        let ids = full ? nil : selection
                        let branch = branchID
                        let copy = try await Task.detached(priority: .userInitiated) {
                            if let branch { return try LibraryStore.exportFolder(branch, from: library, to: target, including: ids) }
                            if compatible { return try LibraryStore.exportLegacy(library, to: target) }
                            if let ids { return try LibraryStore.export(library, to: target, including: ids) }
                            return try LibraryStore.export(library, to: target)
                        }.value
                        dismiss()
                        NSWorkspace.shared.activateFileViewerSelecting([copy.root])
                        workspace.notify("已导出 \(copy.folders.count) 个文件夹、\(copy.documents.count) 篇文档及原件")
                    } else {
                        try await workspace.addLibrary(url: target, create: folder, markdownNative: markdownNative)
                    }
                } catch { problem = error.localizedDescription }
            }
        } catch { problem = error.localizedDescription }
    }
}

extension PreferencesPage {
    var summary: String {
        switch self {
        case .general: "选择下次启动纸屿时要恢复的内容。"
        case .appearance: "选择界面风格和明暗模式。文档主题可在「阅读与编辑」中单独设置。"
        case .reading: "调整正文的显示方式，以及打开文档时的阅读布局。"
        case .libraries: "管理本机知识库和挂载的文件夹。点按路径可在访达中查看位置。"
        case .planner: "配置计划中心的常用入口、项目显示和日程安排。"
        case .backup: "从已有的备份中找回知识库。恢复前可以核对内容和保存位置。"
        case .omniFocus: "在计划中心同步项目、标签与任务，支持多级子任务。"
        case .appleCalendar: "在时间轴和周视图中查看日历安排，按需同步任务。"
        case .appleIntelligence: "润色选区、总结文档，或在日报和周报中使用系统写作工具。"
        case .mcp: "按客户端管理知识库和资料的访问范围。"
        case .diagnostics: "查看设置状态，导出或导入不包含隐私数据的安全快照。"
        }
    }
}

private enum PreferencesCopy {
    static let add = "plus"
    static let defaultLibrary = "本机默认库", remove = "移除", grant = "允许编辑", readOnly = "设为只读"
    static let mountNote = "共享文件夹默认只读。刷新后读取更新，移除挂载会保留磁盘上的所有文档。"
    static let backup = "选择要恢复的知识库备份。"
    static let permissions = "查看连接状态、调整授权或撤销访问。"
    static let pathIcon = "folder", defaultIcon = "internaldrive"
    static let iconSide: CGFloat = 32
    static func size(_ value: Int) -> String { "\(value) pt" }
}

struct Preferences: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var navigation: PreferencesNavigation
    @UIState private var error = ""
    @UIState private var removal: Mount?
    @UIState private var grant: Mount?

    private typealias UI = PreferencesLayout
    private var page: PreferencesPage { navigation.page }

    private typealias Style = PreferencesSurface
    private typealias Copy = PreferencesCopy

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let inset = width < UI.compactWidth ? Style.compactPadding : Style.padding
            HStack(spacing: .zero) {
                PreferencesSidebar(navigation: navigation, close: workspace.preferencesWindow.requestClose)
                    .frame(width: UI.sidebarWidth(for: width))
                Rectangle().fill(Style.line).frame(width: MistLayout.separator)
                VStack(spacing: .zero) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Style.sectionGap) {
                            VStack(alignment: .leading, spacing: Style.titleGap) {
                                Text(page.info.title).font(.system(size: Style.titleFont, weight: .bold))
                                    .accessibilityAddTraits(.isHeader)
                                Text(page.summary).font(.system(size: Style.detailFont))
                                    .foregroundStyle(Style.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            detail
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(inset)
                    }
                    .id(page)
                    if !error.isEmpty {
                        Text(verbatim: error).foregroundStyle(.red).padding(UI.gap)
                    }
                }
            }
            .disabled(!workspace.canShowPreferences)
            .overlay(alignment: .topTrailing) {
                PreferencesCloseButton(close: workspace.preferencesWindow.requestClose)
                    .padding(Style.closeInset)
            }
        }
        .frame(minWidth: UI.minimum.width, idealWidth: UI.ideal.width,
               minHeight: UI.minimum.height, idealHeight: UI.ideal.height)
        .foregroundStyle(Ink.primary)
        .background(Style.canvas)
        .paperPanel(workspace.appearance.style)
        .preferredColorScheme(workspace.appearance.tone.scheme)
        .environmentObject(workspace)
        .onExitCommand { navigation.cancel(close: workspace.preferencesWindow.requestClose) }
        .onChange(of: page) { old, _ in
            if old == .omniFocus { workspace.preferencesWindow.cancelPluginRequests() }
            error = ""
        }
        .confirmationDialog("移除挂载并撤回该库的 MCP 授权？原文件仍保留在磁盘。", isPresented: isPresent($removal),
                            titleVisibility: .visible, presenting: removal) { item in
            Button("移除挂载", role: .destructive) {
                do {
                    guard workspace.canShowPreferences, workspace.local.mounts.contains(item) else { throw MCPPermission.stale }
                    try workspace.remove(item.id)
                } catch { self.error = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("允许写入这个文件夹？改动将直接保存到原库。", isPresented: isPresent($grant),
                            titleVisibility: .visible, presenting: grant) { item in
            Button("允许编辑") { setMode(item) }
            Button("取消", role: .cancel) {}
        }
    }

    @ViewBuilder private var detail: some View {
        switch page {
        case .general:
            PreferencesBlock(PreferencesLabel.startup) {
                PreferencesRow(EditorRestorePolicy.label, hint: EditorRestorePolicy.help) {
                    Toggle(EditorRestorePolicy.label, isOn: Binding(get: { workspace.local.restoresEditors },
                                                                    set: { workspace.setRestoreEditors($0) }))
                        .toggleStyle(.switch).labelsHidden().accessibilityLabel(EditorRestorePolicy.label)
                }
            }
        case .appearance:
            PreferencesBlock(PreferencesLabel.colors) { AppearanceSettings(model: workspace) }
        case .reading: reading
        case .libraries: libraries
        case .planner: PlannerPreferences(model: workspace)
        case .backup:
            PreferencesBlock(PreferencesLabel.backup) {
                PreferencesRow(PreferencesLabel.restoreLibrary, hint: Copy.backup) {
                    Button(PreferencesLabel.restore) { workspace.panel = .backup(nil) }
                        .buttonStyle(PreferencesActionStyle())
                }
            }
        case .mcp:
            PreferencesBlock(PreferencesLabel.access) {
                PreferencesRow(PreferencesLabel.permissions, hint: Copy.permissions) {
                    Button(MCPPanel.menu) { workspace.panel = .mcp }.buttonStyle(PreferencesActionStyle())
                }
            }
        case .diagnostics:
            SettingsDiagnosticsView()
        case .appleCalendar:
            AppleCalendarSettings()
            extensionFooter
        case .omniFocus, .appleIntelligence:
            ExtensionSettings(model: workspace, item: page == .omniFocus ? .omniFocus : .appleIntelligence)
            extensionFooter
        }
    }

    private var extensionFooter: some View {
        HStack {
            Text(PreferencesPage.local).font(.callout).foregroundStyle(Style.secondary)
            Spacer()
            if page == .appleCalendar || (page == .omniFocus && workspace.omniEnabled) {
                Button(PreferencesPage.open) { workspace.openPlannerHome(.calendar) }
                    .buttonStyle(PreferencesActionStyle())
            }
        }
    }

    @ViewBuilder private var reading: some View {
        PreferencesBlock(PreferencesLabel.document) {
            PreferencesRow(PreferencesLabel.size) {
                Picker(PreferencesLabel.size, selection: Binding(get: { workspace.local.size },
                                                set: { value in workspace.update { $0.size = value } })) {
                    ForEach(ReadingSize.allCases, id: \.self) { size in Text(Copy.size(size.rawValue)).tag(size) }
                }.labelsHidden().fixedSize().accessibilityLabel(PreferencesLabel.size)
            }
            PreferencesDivider()
            DocumentThemeSetting(model: workspace)
        }
        PreferencesBlock(PreferencesLabel.layout) {
            PreferencesRow(PreferencesLabel.focus, hint: PreferencesLabel.focusHint) {
                Toggle(PreferencesLabel.focus, isOn: Binding(get: { workspace.local.prefersFocus },
                                                            set: { workspace.preferFocus($0) }))
                    .toggleStyle(.switch).labelsHidden().accessibilityLabel(PreferencesLabel.focus)
            }
            if workspace.appearance.style == .plain {
                PreferencesDivider()
                PreferencesRow(PaperStyle.outline) {
                    Toggle(PaperStyle.outline, isOn: $workspace.appearance.outline)
                        .toggleStyle(.switch).labelsHidden().accessibilityLabel(PaperStyle.outline)
                }
            }
        }
    }

    @ViewBuilder private var libraries: some View {
        PreferencesBlock(PreferencesLabel.example) {
            PreferencesRow(Desktop.showSample) {
                Toggle(Desktop.showSample, isOn: Binding(get: { workspace.local.examples }, set: { _ in workspace.toggleExamples() }))
                    .toggleStyle(.switch).labelsHidden().accessibilityLabel(Desktop.showSample)
            }
        }
        PreferencesBlock(PreferencesLabel.mounts) {
            HStack {
                if let local = workspace.shelves.first(where: { $0.mode == .local }) {
                    folder(local.library.name, path: local.library.root, detail: Copy.defaultLibrary, icon: Copy.defaultIcon)
                    Button(PreferencesLabel.verify) { workspace.panel = .audit(local) }
                        .buttonStyle(PreferencesActionStyle())
                } else {
                    folder(Desktop.myName, path: workspace.files.myLibrary, detail: PreferencesLabel.offline, icon: Copy.defaultIcon)
                    Button(PreferencesLabel.verify) { workspace.panel = .auditFolder(workspace.files.myLibrary, nil) }
                        .buttonStyle(PreferencesActionStyle())
                }
            }
            ForEach(workspace.local.mounts) { mount in
                let loaded = workspace.shelves.first { $0.id == mount.id }
                PreferencesDivider()
                HStack {
                    folder(loaded?.displayName ?? mount.url.lastPathComponent,
                           path: mount.url, detail: loaded == nil ? PreferencesLabel.offline : mount.mode.label)
                    Button(PreferencesLabel.verify) {
                        if let loaded { workspace.panel = .audit(loaded) }
                        else { workspace.panel = .auditFolder(mount.url, mount.id) }
                    }.buttonStyle(PreferencesActionStyle())
                    if loaded != nil {
                        Button(mount.mode == .readOnly ? Copy.grant : Copy.readOnly) {
                            if mount.mode == .readOnly { grant = mount } else { setMode(mount) }
                        }.buttonStyle(PreferencesActionStyle())
                    }
                    Button(Copy.remove) { removal = mount }.buttonStyle(PreferencesActionStyle())
                }
            }
            PreferencesDivider()
            Button(action: mountFolder) {
                Label(PreferencesLabel.mount, systemImage: Copy.add)
                    .font(.system(size: Style.rowFont)).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        Text(Copy.mountNote).foregroundStyle(Style.secondary).font(.callout)
    }

    private func folder(_ name: String, path: URL, detail: String, icon: String = Copy.pathIcon) -> some View {
        HStack(spacing: UI.gap) {
            Image(systemName: icon).foregroundStyle(Ink.secondary)
                .frame(width: Copy.iconSide, height: Copy.iconSide).background(Ink.wash, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                HStack {
                    Text(verbatim: name).lineLimit(UI.singleLine).help(name)
                    Text(detail).font(.caption).foregroundStyle(Style.secondary).fixedSize()
                }
                Button { NSWorkspace.shared.activateFileViewerSelecting([path]) } label: {
                    Text(verbatim: path.path).font(.system(size: Style.detailFont, design: .monospaced))
                        .foregroundStyle(Style.secondary).lineLimit(UI.singleLine).truncationMode(.middle)
                }.buttonStyle(.plain).help(path.path)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func mountFolder() {
        guard let url = FilePanels.directory(FolderOpeningUI.mountPicker, action: FolderOpeningUI.mountAction) else { return }
        Task {
            guard workspace.canShowPreferences else { return }
            do { try await workspace.addLibrary(url: url) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func setMode(_ mount: Mount) {
        guard workspace.canShowPreferences else { return }
        do { try workspace.toggleWrite(mount) } catch { self.error = error.localizedDescription }
    }
    private func isPresent(_ binding: Binding<Mount?>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue != nil }, set: { show in if !show { binding.wrappedValue = nil } })
    }
}
