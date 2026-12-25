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
                    }.pickerStyle(.segmented).labelsHidden()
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

struct Preferences: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var error = ""
    @UIState private var removal: Mount?
    @UIState private var grant: Mount?

    @UIState private var page: PreferencesPage

    init(page: PreferencesPage = .general) {
        _page = State(initialValue: page)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.toolbarInset) {
            HStack {
                Text(PreferencesPage.title)
                    .font(workspace.appearance.style == .plain ? PaperLayout.heading : .title2.weight(.semibold))
                Spacer()
                Picker(PreferencesPage.title, selection: $page) {
                    ForEach(PreferencesPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: PreferencesPage.switchWidth)
            }
            switch page {
            case .general:
                general
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
            case .extensions: ExtensionSettings(model: workspace)
            }
            HStack {
                if page == .general {
                    Button("挂载文件夹…") {
                        guard let url = FilePanels.directory(FolderOpeningUI.mountPicker, action: FolderOpeningUI.mountAction) else { return }
                        Task { do { try await workspace.addLibrary(url: url) } catch { self.error = error.localizedDescription } }
                    }
                } else {
                    Text(PreferencesPage.local).font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer()
                if page == .extensions && workspace.omniEnabled {
                    Button(PreferencesPage.open) {
                        workspace.plans.reload()
                        workspace.panel = .planner(nil)
                    }
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PreferencesPage.padding).frame(width: Desktop.sheetWidth, height: PaperLayout.settingsHeight)
        .disabled(workspace.inProgress)
        .confirmationDialog("移除挂载并撤回该库的 MCP 授权？原文件仍保留在磁盘。", isPresented: isPresent($removal),
                            titleVisibility: .visible, presenting: removal) { item in
            Button("移除挂载", role: .destructive) {
                do { try workspace.remove(item.id) } catch { self.error = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("允许写入这个文件夹？改动将直接保存到原库。", isPresented: isPresent($grant),
                            titleVisibility: .visible, presenting: grant) { item in
            Button("允许编辑") { setMode(item) }
            Button("取消", role: .cancel) {}
        }
    }

    @ViewBuilder private var general: some View {
        HStack {
            Toggle(Desktop.showSample, isOn: Binding(get: { workspace.local.examples }, set: { _ in workspace.toggleExamples() }))
            Spacer()
            Picker("正文字号", selection: Binding(get: { workspace.local.size }, set: { value in workspace.update { $0.size = value } })) {
                ForEach(ReadingSize.allCases, id: \.self) { size in Text("\(size.rawValue) pt").tag(size) }
            }.fixedSize()
        }
        AppearanceSettings(model: workspace)
        HStack {
            Toggle("打开文档时进入专注阅读", isOn: Binding(get: { workspace.local.prefersFocus },
                                                       set: { workspace.preferFocus($0) }))
                .help("阅读时按 ⇧⌘F 切换布局，也会记住选择。")
            Spacer()
            Toggle(EditorRestorePolicy.label, isOn: Binding(get: { workspace.local.restoresEditors },
                                                            set: { workspace.setRestoreEditors($0) }))
                .help(EditorRestorePolicy.help)
        }
        Divider()
        HStack {
            Text("已挂载的文件夹").font(.headline)
            Spacer()
            Button(MCPPanel.menu) { workspace.panel = .mcp }
            Button("从备份恢复…") { workspace.panel = .backup(nil) }.disabled(workspace.inProgress)
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                if let local = workspace.shelves.first(where: { $0.mode == .local }) {
                    HStack {
                        folder(local.library.name, path: local.library.root, detail: "本机默认库")
                        Button("校验") { workspace.panel = .audit(local) }
                    }
                } else {
                    HStack {
                        folder(Desktop.myName, path: Desktop.myLibrary, detail: "未连接")
                        Button("校验") { workspace.panel = .auditFolder(Desktop.myLibrary, nil) }
                    }
                }
                ForEach(workspace.local.mounts) { mount in
                    let loaded = workspace.shelves.first { $0.id == mount.id }
                    Divider()
                    HStack {
                        folder(loaded?.displayName ?? mount.url.lastPathComponent,
                               path: mount.url, detail: loaded == nil ? "未连接" : mount.mode.label)
                        Button("校验") {
                            if let loaded { workspace.panel = .audit(loaded) }
                            else { workspace.panel = .auditFolder(mount.url, mount.id) }
                        }
                        if loaded != nil {
                            Button(mount.mode == .readOnly ? "允许编辑" : "设为只读") {
                                if mount.mode == .readOnly { grant = mount } else { setMode(mount) }
                            }
                        }
                        Button("移除") { removal = mount }
                    }
                }
            }.padding(.trailing, 6)
        }
        Text("共享文件夹默认只读。刷新后读取更新。移除挂载会保留磁盘上的所有文档。")
            .foregroundStyle(.secondary).font(.callout)
    }

    private func folder(_ name: String, path: URL, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            Button { NSWorkspace.shared.activateFileViewerSelecting([path]) } label: {
                Text(path.path).font(.caption).lineLimit(1).truncationMode(.middle)
            }.buttonStyle(.link).help(path.path)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func setMode(_ mount: Mount) {
        do { try workspace.toggleWrite(mount) } catch { self.error = error.localizedDescription }
    }
    private func isPresent(_ binding: Binding<Mount?>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue != nil }, set: { show in if !show { binding.wrappedValue = nil } })
    }
}
