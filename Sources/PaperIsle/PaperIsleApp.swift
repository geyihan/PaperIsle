import OSLog
import SwiftUI
import IsleCore
import IsleStorage

enum Workbench {
    static let quickKey: KeyEquivalent = "p"
    static let boardKey: KeyEquivalent = "b"
    static let modifiers: EventModifiers = [.shift, .command]
    static let quickSymbol = "doc.text.magnifyingglass"
    static let quickHelp = "快速打开笔记、任务、项目与命令 ⇧⌘P"
    static let checklistSymbol = "checklist"
    static let boardSymbol = "rectangle.split.3x1"
    static let boardHelp = "按状态查看当前目录和所有子文件夹的文档 ⇧⌘B"
}

@main
struct PaperIsleApp: App {
    @StateObject private var model = Workspace()
    @StateObject private var capture = CaptureController()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    var body: some Scene {
        Window(Policy.displayName, id: Policy.app) {
            RootView(model: model)
                .preferredColorScheme(model.appearance.tone.scheme)
                .frame(minWidth: Desktop.minSize.width, minHeight: Desktop.minSize.height)
                .ignoresSafeArea(.container, edges: .top)
                .task {
                    delegate.workspace = model
                    let reopen = { [openWindow] in openWindow(id: Policy.app) }
                    delegate.reopen = reopen
                    delegate.capture = capture
                    capture.connect(model, reopen: reopen)
                    model.launch()
                    model.resumeFocusIfNeeded()
                }
                .onOpenURL { url in model.openURL(url) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: Desktop.launchSize.width, height: Desktop.launchSize.height)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建笔记") { model.newDocument() }.keyboardShortcut("n")
                    .disabled(!model.canStartDocument)
                Button(ClosedEditors.label) { model.reopenEditor() }
                    .keyboardShortcut(ClosedEditors.shortcut, modifiers: Workbench.modifiers)
                    .disabled(!model.canReopenEditor)
                if !model.editorTabs.isEmpty || model.selection.article != nil || model.showingPlannerHome {
                    Button(PlannerHomeUI.back) { model.returnToLibrary() }
                        .keyboardShortcut("0").disabled(model.panel != nil || model.plannerHomeLocked || (!model.showingPlannerHome && model.activeEditorID == nil && model.browsing))
                    Button("上一个笔记标签") { model.cycleEditor(TabPolicy.previous) }
                        .keyboardShortcut("[", modifiers: [.command, .shift]).disabled(model.panel != nil)
                    Button("下一个笔记标签") { model.cycleEditor(TabPolicy.next) }
                        .keyboardShortcut("]", modifiers: [.command, .shift]).disabled(model.panel != nil)
                }
                Button("草稿箱…") { model.panel = .drafts(nil) }
                    .keyboardShortcut("d", modifiers: [.command, .shift]).disabled(model.panel != nil || model.inProgress)
                Button("模板中心…") { model.panel = .templates(nil) }
                    .keyboardShortcut("n", modifiers: [.command, .option]).disabled(model.panel != nil || model.inProgress)
                Button("导入资料…") { model.browseFiles() }.keyboardShortcut("o")
                    .disabled(model.plannerHomeLocked)
                Button(FolderOpeningUI.importFolder) { model.browseDirectory() }
                    .keyboardShortcut("o", modifiers: [.command, .option])
                Button("同步访达文件夹…") {
                    if let shelf = model.commandShelf { model.panel = .folderSync(shelf.library, model.commandFolderID) }
                }.disabled(model.panel != nil || model.inProgress || model.commandShelf?.mode.writable != true)
                Button("新建文件夹…") { model.startFolder() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(model.panel != nil || model.inProgress || model.commandFolderParent?.mode.writable != true)
                Divider()
                Button("新建知识库…") { model.panel = .create }
                    .disabled(model.panel != nil || model.inProgress)
                Button(FolderOpeningUI.open) { model.browseDirectory() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.panel != nil || model.inProgress)
                Button("知识库用量…") {
                    if let shelf = model.commandShelf { model.panel = .usage(shelf.library) }
                }.disabled(model.panel != nil || model.commandShelf == nil)
                Button("导出知识库副本…") {
                    if let library = model.commandLibrary?.library { model.panel = .export(library) }
                }.disabled(model.panel != nil || model.inProgress || model.commandLibrary == nil)
                Button(SidebarAction.recovery) { model.panel = .recovery }
                    .disabled(model.panel != nil || model.inProgress)
                Button("新建智能文件夹…") { model.panel = .smart(SmartRule()) }
                    .disabled(model.panel != nil || model.inProgress)
                Button("跳转文件夹…") { model.panel = .jump }.keyboardShortcut("p")
                    .disabled(model.panel != nil)
            }
            CommandGroup(after: .toolbar) {
                DocumentThemeOptions(model: model)
                    .disabled(model.inProgress || model.panel != nil)
                Menu(PaperStyle.label) {
                    Picker(PaperStyle.label, selection: $model.appearance.style) {
                        ForEach(PaperStyle.allCases, id: \.self) { option in Text(option.title).tag(option) }
                    }.pickerStyle(.inline)
                    if model.appearance.style == .plain {
                        Divider()
                        Toggle(PaperStyle.outline, isOn: $model.appearance.outline)
                    }
                }
                    .disabled(model.inProgress || model.panel != nil)
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }), let reopen = delegate.reopen {
                        model.preferencesWindow.presentAfterReopening(model, reopen: reopen)
                    } else {
                        model.showPreferences()
                    }
                }.keyboardShortcut(",")
                    .disabled(!model.canShowPreferences)
            }
            CommandGroup(after: .appSettings) {
                Button(CaptureController.Copy.action) { capture.showCapture() }
                Toggle(CaptureController.Copy.status, isOn: $capture.menuEnabled)
                Toggle(CaptureController.Copy.shortcut, isOn: $capture.shortcutEnabled)
                if let issue = capture.shortcutIssue { Text(verbatim: issue) }
            }
            CommandMenu("知识库") {
                Button(TrailDirection.back.title) { model.travel(.back) }
                    .keyboardShortcut(TrailDirection.back.key).disabled(!model.canTravel(.back))
                Button(TrailDirection.forward.title) { model.travel(.forward) }
                    .keyboardShortcut(TrailDirection.forward.key).disabled(!model.canTravel(.forward))
                Divider()
                Button("快速打开…") { model.panel = .quickOpen }
                    .keyboardShortcut(Workbench.quickKey, modifiers: Workbench.modifiers)
                    .disabled(model.panel != nil || model.inProgress || model.plannerHomeLocked)
                Button(PlanPolicy.groupLabel) { model.openPlannerHome(.calendar) }
                    .keyboardShortcut(KeyEquivalent(PlanPolicy.key), modifiers: Workbench.modifiers)
                    .disabled(model.panel != nil || model.inProgress || model.plannerHomeLocked)
                Button(OmniTodayUI.shortTitle) { model.openPlannerHome(.today) }
                    .disabled(model.panel != nil || model.inProgress || model.plannerHomeLocked)
                Button(SidebarAction.refresh) { model.refresh() }.keyboardShortcut("r")
                    .disabled(model.panel != nil || model.inProgress)
                Button(TopicUI.entry) { model.showTopic() }
                    .disabled(!model.canOpenTopic)
                Button(CitationUI.command) { model.showCitationReview() }
                    .disabled(!model.canReviewCitations)
                Button("文档看板…") {
                    if let shelf = model.commandShelf { model.panel = .board(shelf, model.commandFolderID) }
                }.keyboardShortcut(Workbench.boardKey, modifiers: Workbench.modifiers)
                    .disabled(model.panel != nil || model.inProgress || model.commandShelf == nil)
                Divider()
                if let shelf = model.commandShelf, shelf.mode.writable {
                    PublicationButton(model: model, shelf: shelf, folderID: model.commandFolderID, followsActiveTab: true)
                }
                Button("管理发布…") { model.panel = .publications }
                    .disabled(model.panel != nil || model.inProgress)
                Button("订阅更新…") { model.panel = .subscriptions }
                    .disabled(model.panel != nil || model.inProgress)
                Button(MCPPanel.menu) { model.panel = .mcp }
                    .disabled(model.panel != nil || model.inProgress)
                Divider()
                Menu("管理标签") {
                    ForEach(model.shelves) { shelf in
                        Button(shelf.displayName) { model.panel = .tags(shelf) }
                    }
                }.disabled(model.panel != nil || model.inProgress || model.shelves.isEmpty)
                Button("健康检查…") { if let shelf = model.commandLibrary { model.panel = .health(shelf) } }
                    .disabled(model.panel != nil || model.commandLibrary == nil || model.inProgress)
                Button("重复资料…") { if let shelf = model.commandLibrary { model.panel = .duplicates(shelf) } }
                    .disabled(model.panel != nil || model.commandLibrary == nil || model.inProgress)
                Divider()
                Button(OCRLayout.menu) {
                    guard model.activeEditorID == nil || model.commandShelf != nil else {
                        model.rejectInvalidDestination()
                        return
                    }
                    model.panel = .recognition(model.recognitionScope)
                }
                    .keyboardShortcut(OCRLayout.shortcut, modifiers: [.option, .command])
                    .disabled(model.panel != nil || model.inProgress)
                Button(BackupLayout.menu) {
                    guard let target = model.commandFolderParent else {
                        if model.activeEditorID == nil && model.scope.libraryID == nil { model.panel = .backup(nil) }
                        else { model.rejectInvalidDestination() }
                        return
                    }
                    model.panel = .backup(target)
                }
                    .keyboardShortcut(BackupLayout.key, modifiers: [.option, .command])
                    .disabled(model.panel != nil || model.inProgress)
                Button("校验当前库文件…") { if let shelf = model.commandLibrary { model.panel = .audit(shelf) } }
                    .disabled(model.panel != nil || model.commandLibrary == nil || model.inProgress)
                Button("选择知识库文件夹校验…") {
                    if let url = FilePanels.directory("选择纸屿知识库，校验不会写入或挂载。", action: "校验") {
                        model.panel = .auditFolder(url, nil)
                    }
                }.disabled(model.panel != nil || model.inProgress)
            }
            CommandMenu("写作") {
                ForEach(Array(TabPolicy.numberKeys.indices), id: \.self) { index in
                    if model.visibleEditorTabs.indices.contains(index) {
                        let tab = model.visibleEditorTabs[index]
                        Button("切换到「\(tab.tabName)」") { model.activateEditor(tab.id) }
                            .keyboardShortcut(model.editorTabShortcut(for: TabPolicy.numberKeys[index]))
                            .disabled(model.panel != nil)
                    }
                }
                Divider()
                Button(WritingSidebarStyle.toggle) { model.toggleWritingDirectory() }
                    .keyboardShortcut(WritingPanelStyle.sidebarKey, modifiers: [.command, .option])
                    .disabled(model.panel != nil || model.visibleTabSelection == nil || model.activeEditor?.panels.state.focused == true)
                Button("文档信息") {
                    if model.canSwitchEditor { model.activeEditor?.commands.send(.inspector) }
                }
                .keyboardShortcut(WritingPanelStyle.inspectorKey, modifiers: [.command, .option])
                .disabled(model.panel != nil || model.activeEditor?.isReadOnly != false)
            }
            CommandMenu("阅读") {
                let readerUnavailable = model.panel != nil || model.activeReader == nil
                let hiddenArticle = model.showingPlannerHome || model.activeEditorID != nil || model.browsing || model.panel != nil
                Button("知识库目录") { model.showDirectory() }.keyboardShortcut("1").disabled(model.panel != nil)
                Button("打开阅读") { if let key = model.readingDestination { model.choose(key) } }
                    .keyboardShortcut("2").disabled(model.activeEditorID != nil || model.readingDestination == nil || model.busySearching || model.panel != nil)
                Divider()
                Button("摘录所选文字…") { model.captureSelection.send() }
                    .keyboardShortcut("h", modifiers: [.shift, .command]).disabled(readerUnavailable)
                if model.omniEnabled {
                    Button(TaskLinkPolicy.menu) {
                        if let entry = model.activeReader { model.showTaskLinks(entry) }
                    }.disabled(readerUnavailable || model.inProgress)
                }
                Button("我的摘录…") { model.panel = .clippings(nil) }
                    .keyboardShortcut("l", modifiers: [.shift, .command]).disabled(model.panel != nil)
                Divider()
                Button("搜索当前范围") { model.beginSearch() }.keyboardShortcut("k").disabled(model.panel != nil)
                Button("搜索全部知识库") { model.beginSearch(global: true) }
                    .keyboardShortcut("k", modifiers: [.shift, .command]).disabled(model.panel != nil)
                Button("高级搜索…") { model.panel = .advancedSearch }
                    .keyboardShortcut("f", modifiers: [.option, .command]).disabled(model.panel != nil)
                Button(SemanticUI.command) { model.panel = .semanticSearch(nil) }
                    .disabled(model.panel != nil || model.inProgress || model.activeEditorID != nil)
                Button(QuestionUI.command) { model.showLibraryQuestion() }
                    .disabled(!model.canAskLibrary)
                Button(SemanticUI.similar) {
                    if let entry = model.selected { model.beginSimilarity(entry) }
                }
                .disabled(model.panel != nil || model.showingPlannerHome || model.browsing || model.selected == nil ||
                          model.activeEditorID != nil || !SemanticScopeStamp.ready(model))
                Button("保存当前搜索…") { model.panel = .saveSearch }
                    .disabled(!model.hasConditions || model.busySearching || model.queryIssue != nil || model.panel != nil)
                Button("最近访问") { model.showRecent() }.keyboardShortcut("3").disabled(model.panel != nil)
                Button("文内查找") { model.readingActions.send(.find) }.keyboardShortcut("f")
                    .disabled(readerUnavailable)
                Button("查找下一处") { model.readingActions.send(.next) }.keyboardShortcut("g")
                    .disabled(readerUnavailable)
                Button("查找上一处") { model.readingActions.send(.previous) }
                    .keyboardShortcut("g", modifiers: [.shift, .command]).disabled(readerUnavailable)
                Button("目录与原文") { model.readingActions.send(.outline) }
                    .keyboardShortcut("t", modifiers: [.option, .command]).disabled(readerUnavailable)
                Button("回到开头") { model.readingActions.send(.start) }
                    .disabled(readerUnavailable)
                Divider()
                Button("上一篇") { model.chooseOffset(-1) }.keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(hiddenArticle || model.busySearching)
                Button("下一篇") { model.chooseOffset(1) }.keyboardShortcut(.downArrow, modifiers: .command)
                    .disabled(hiddenArticle || model.busySearching)
                Button(model.focus ? "退出专注阅读" : "专注阅读") { model.preferFocus(!model.focus) }
                    .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(hiddenArticle || model.selected == nil)
                Button("编辑当前文档") { if let entry = model.selected { model.editCurrentArticle(entry) } }
                    .keyboardShortcut("e").disabled(hiddenArticle || model.selected?.mode.writable != true)
                Button("版本历史…") { if let entry = model.selected { model.panel = .history(entry) } }
                    .disabled(hiddenArticle || model.selected?.mode == .example || model.selected == nil)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: Workspace?
    weak var capture: CaptureController?
    var reopen: (() -> Void)?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func willSleep(_ notification: Notification) {
        workspace?.focusSession?.prepareForSleep()
    }
    @objc private func didWake(_ notification: Notification) {
        workspace?.focusSession?.finishSleep()
        Task { @MainActor [weak self] in self?.workspace?.updateOmniRefresh() }
    }
    func applicationDidBecomeActive(_ notification: Notification) { workspace?.updateOmniRefresh() }
    func applicationDidResignActive(_ notification: Notification) { workspace?.updateOmniRefresh() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard workspace?.extensions.background == true || capture?.staysRunning == true,
              !flag || !sender.windows.contains(where: { $0.isVisible && $0.canBecomeMain }),
              let reopen else { return true }
        reopen()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        workspace?.extensions.background != true && capture?.staysRunning != true
    }
    func applicationWillTerminate(_ notification: Notification) {
        capture?.shutdown()
        MCPPrivateClipboard.shared.clear()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        workspace?.omniRefresh.stop()
        workspace?.finishReading()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let workspace, workspace.mcpReviewPending {
            workspace.notify(MCPPanel.pendingReview)
            return .terminateCancel
        }
        let unchanged = capture?.draft.exitCheck()
        guard capture?.allowsTermination() != false else { return .terminateCancel }
        guard let model = workspace else { return unchanged?() == false ? .terminateCancel : .terminateNow }
        if model.inProgress || model.omniWrites.busy || model.planner.planWrites.busy { NSSound.beep(); return .terminateCancel }
        if model.planner.homeDraft || model.plannerHomeHasSheet {
            model.notify(PlannerHomeUI.pending)
            return .terminateCancel
        }
        guard ReportSession.flushAll() else { NSSound.beep(); return .terminateCancel }
        switch model.panel {
        case .taskLinks where model.taskTransfer.busy: NSSound.beep(); return .terminateCancel
        case .clippings where !model.writingClipping: break
        case .templates where !model.editingTemplate: break
        case .taskLinks where !model.taskTransfer.editing: break
        case .planner where !model.editingPlan: break
        case .none where model.plannerHomeLocked, .summary, .topic, .capture, .clippings, .templates, .taskLinks, .planner:
            let prompt = NSAlert()
            prompt.messageText = "文档仍在编辑中"
            prompt.informativeText = "退出会丢失尚未保存的内容。"
            prompt.addButton(withTitle: "继续编辑")
            prompt.addButton(withTitle: "放弃并退出")
            guard prompt.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        default: break
        }
        return model.editorTermination(sender) { [weak self] in
            if model.mcpReviewPending {
                model.notify(MCPPanel.pendingReview)
                return false
            }
            guard unchanged?() == false else { return true }
            Desktop.log.info("Quit cancelled after quick capture changed")
            self?.capture?.showCapture()
            return false
        }
    }
}

extension Workspace {
    func editorTabShortcut(for key: Character) -> KeyboardShortcut? {
        // The embedded calendar registers these shortcuts in its own toolbar.
        if plannerHomeSection == .calendar,
           key == PlanQuadrantUI.key.character || key == TaskBoardUI.key.character { return nil }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: [.command, .option])
    }

    func browseFiles() {
        let urls = FilePanels.documents(oneTopic: false)
        if !urls.isEmpty { receive(urls) }
    }
    func browseDirectory() {
        guard canSwitchEditor, panel == nil || panel?.id == Panel.create.id,
              let folder = FilePanels.directory(FolderOpeningUI.picker, action: FolderOpeningUI.choose) else { return }
        panel = .openFolder(folder)
    }
}

struct RootView: View {
    @ObservedObject var model: Workspace
    @UIState private var targeted = false
    @UIState private var plannerSidebar: Bool?
    @Environment(\.accessibilityReduceTransparency) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast

    private var plain: Bool { model.appearance.style == .plain }

    private var material: MistMaterial {
        MistMaterial.resolve(enabled: !plain && model.appearance.glass, reduced: reduced,
                             increasedContrast: contrast == .increased)
    }

    var body: some View {
        HStack(spacing: .zero) {
            if let focusSession = model.focusSession {
                FocusSplitRail(model: model, session: focusSession)
                Rectangle().fill(Ink.edge).frame(width: MistLayout.separator)
            }
            VStack(spacing: .zero) {
                if !model.visibleEditorTabs.isEmpty {
                    EditorTabBar(model: model).disabled(model.plannerHomeLocked)
                }
                ReferenceSplit(model: model) {
                    ZStack {
                        // Keep the folder scroll view alive behind writing and reading
                        // tabs. Inactive library controls must not receive keystrokes.
                        if model.libraryVisible || model.showingHome {
                            library.opacity(model.libraryVisible ? 1 : 0)
                                .disabled(!model.libraryVisible)
                                .allowsHitTesting(model.libraryVisible)
                                .accessibilityHidden(!model.libraryVisible)
                        }
                        // Keep a single mounted writer for both presentations.
                        // The library header and navigation remain interactive.
                        EditorStack(model: model)
                            .padding(.top, model.libraryEditor == nil ? .zero : libraryHeader)
                            .padding(.leading, model.libraryEditor == nil ? .zero : libraryRail)
                            .allowsHitTesting(model.activeEditorID != nil)
                            .accessibilityHidden(model.activeEditorID == nil)
                    }
                }
            }
        }
        .onChange(of: model.trailStop, initial: true) { _, next in
            if let next, next != model.browseTrail.current { model.browseTrail.record(next) }
        }
        .background {
            PreferencesAnchor(controller: model.preferencesWindow)
            if !model.editorTabs.isEmpty || model.reference != nil || model.showingPlannerHome {
                EditorWindowBridge(model: model)
            }
        }
        .background(plain ? Ink.sheet : Ink.chrome)
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(Ink.primary).paperTint()
        .overlay(alignment: .bottom) {
            if let status = model.status {
                Text(status).font(.callout).padding(.horizontal, 14).padding(.vertical, 7)
                    .mistCapsule().padding(.bottom)
            }
        }
        .environment(\.mistMaterial, material)
        .overlay { if targeted { RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.accent, lineWidth: 2) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.panel == nil, !model.showingPlannerHome, model.activeEditor == nil, !urls.isEmpty, urls.allSatisfy({ $0.isFileURL }) else { return false }
            model.receive(urls)
            return true
        } isTargeted: { targeted = $0 }
        .onChange(of: model.panel?.id) { _, panel in
            if panel != nil { model.preferencesWindow.mainPanelOpened() }
        }
        .onDisappear { model.preferencesWindow.close() }
        .sheet(item: $model.panel) { panel in
            sheet(panel).paperPanel(model.appearance.style).environmentObject(model)
                .preferredColorScheme(model.appearance.tone.scheme)
        }
        .confirmationDialog("从知识库移除文档？", isPresented: Binding(get: { model.removal != nil },
                            set: { if !$0 { model.removal = nil } }), titleVisibility: .visible, presenting: model.removal) { item in
            Button("移除文档", role: .destructive) {
                Task { do { try await model.removeDocument(item) } catch { model.report(error) } }
            }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text("「\(item.doc.title)」及其独占的原件副本将移出当前库。本机会在回收站保留副本，导入前的原文件保持不变。")
        }
        .alert("纸屿", isPresented: Binding(get: { model.errorMessage != nil && model.panel == nil },
                                          set: { if !$0 { model.errorMessage = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(model.errorMessage ?? "") }
        .environment(\.paperStyle, model.appearance.style)
        .environment(\.appleWritingEnabled, model.appleWritingEnabled)
    }

    private var libraryHeader: CGFloat {
        if plain { return PaperLayout.barHeight }
        return model.focus ? MistLayout.barHeight : Desktop.toolbarHeight + MistLayout.separator
    }

    private var libraryRail: CGFloat {
        guard !model.focus, model.reference == nil else { return .zero }
        return plain ? PaperLayout.sideWidth : Desktop.sidebarWidth + MistLayout.separator
    }

    private var library: some View {
        GeometryReader { proxy in
            let sideWidth = plain ? PaperLayout.sideWidth : Desktop.sidebarWidth + MistLayout.separator
            let fits = proxy.size.width >= PlannerLayout.min.width + sideWidth
            let sidebar = plannerSidebar ?? fits
            libraryWorkspace(sidebar: model.showingPlannerHome ? sidebar : !model.focus && model.reference == nil)
        }
        .onChange(of: model.showingPlannerHome) { _, active in
            if !active { plannerSidebar = nil }
        }
    }

    private func libraryWorkspace(sidebar: Bool) -> some View {
        VStack(spacing: .zero) {
            if model.showingPlannerHome {
                PlannerHomeBar(model: model, sidebar: sidebar) { plannerSidebar = !sidebar }
            } else { TopBar(model: model) }
            if (!model.focus || model.showingPlannerHome) && !plain {
                Rectangle().fill(Ink.edge).frame(height: MistLayout.separator)
            }
            HStack(spacing: 0) {
                if sidebar {
                    Sidebar(model: model).frame(width: plain ? PaperLayout.sideWidth : Desktop.sidebarWidth)
                        .disabled(model.plannerHomeLocked)
                    if !plain { Rectangle().fill(Ink.edge).frame(width: MistLayout.separator) }
                    if !model.showingPlannerHome, !model.browsing, model.selection.article == nil, model.libraryEditor == nil {
                        DocumentList(model: model).frame(width: Desktop.listWidth)
                        Rectangle().fill(Ink.edge).frame(width: MistLayout.separator)
                    }
                }
                ZStack {
                    if model.showingHome || (model.browsing && !model.showingRecent) {
                        LibraryBrowser(model: model)
                            .opacity(model.browsing && !model.showingPlannerHome ? 1 : 0)
                            .disabled(model.showingPlannerHome)
                            .allowsHitTesting(model.browsing && !model.showingPlannerHome)
                            .accessibilityHidden(!model.browsing || model.showingPlannerHome)
                    }
                    if model.showingPlannerHome {
                        PlannerHomePane(model: model)
                    } else if model.browsing {
                        if model.showingRecent { RecentDocuments(model: model) }
                    } else if model.libraryEditor == nil && model.activeEditorID == nil {
                        if let entry = model.selected {
                            VStack(spacing: .zero) {
                                if let writer = model.editor(for: entry.id), writer.openedRoot == entry.library.root {
                                    LibraryArticleDraftHint(model: model, editor: writer, entry: entry)
                                } else if entry.mode.writable, model.hasArticleDraft(entry.id) {
                                    LibraryArticleNotice(model: model, entry: entry, text: LibraryArticleUI.pending,
                                                         action: LibraryArticleUI.review)
                                }
                                Reader(model: model, entry: entry).id(ReadingRevision(entry))
                            }
                        } else if model.inProgress || model.busySearching {
                            ProgressView().controlSize(.small)
                        } else { empty }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(model.focus ? Ink.paper : Ink.sheet)
            }
        }
    }

    @ViewBuilder private func sheet(_ panel: Panel) -> some View {
        switch panel {
        case .drafts(let preferred): DraftCenter(model: model, preferred: preferred)
        case .tags(let shelf): TagCenter(model: model, shelf: shelf)
        case .quickOpen: QuickOpenSheet(model: model)
        case .companion(let request):
            OmniCompanionSheet(model: model, request: request)
        case .planner(let seed, let today):
            let restored = model.planner.returnFilter
            PlanCenter(model: model, seed: seed, filter: restored ?? PlanFilter(), startToday: today)
                .onAppear { model.planner.returnFilter = nil }
        case let .board(shelf, folder): BoardSheet(model: model, shelf: shelf, folderID: folder)
        case .templates(let source): TemplateCenter(model: model, source: source)
        case .health(let shelf): LibraryHealthSheet(model: model, shelf: shelf)
        case .duplicates(let shelf): DuplicateSheet(model: model, shelf: shelf)
        case .audit(let shelf): AuditSheet(root: shelf.library.root, expectedID: shelf.id, revision: shelf.library.revision)
        case let .auditFolder(root, id): AuditSheet(root: root, expectedID: id, revision: nil)
        case .mcp: MCPPanel(model: model)
        case .advancedSearch: SearchSheet(model: model)
        case .semanticSearch(let seed): SemanticSearchSheet(model: model, seed: seed)
        case .citationReview: CitationReviewSheet(model: model)
        case .libraryQuestion: LibraryQuestionSheet(model: model)
        case .saveSearch: SaveSearchSheet(model: model)
        case .recovery: RecoverySheet()
        case .backup(let shelf): BackupSheet(model: model, shelf: shelf)
        case .migration(let library): MigrationSheet(model: model, library: library)
        case .recognition(let scope): OCRSheet(model: model, scope: scope)
        case .placeIcon(let target): PlaceIconSheet(model: model, target: target)
        case let .folderInfo(library, folder): FolderProfileSheet(library: library, folder: folder)
        case let .trashFolder(library, folder): TrashFolderSheet(library: library, folder: folder)
        case .jump: FolderJump()
        case .smart(let rule): SmartFolderSheet(rule)
        case .shortcut(let entry): ShortcutSheet(entry: entry)
        case .relations(let entry): DocumentRelations(entry: entry)
        case .subscription(let shelf): SubscriptionSheet(shelf: shelf)
        case .subscriptions: SubscriptionCenter(model: model)
        case .publications: PublicationsCenter(model: model)
        case let .publication(shelf, folder): PublicationSheet(model: model, shelf: shelf, folderID: folder)
        case .history(let entry): DocumentHistorySheet(entry: entry)
        case let .folderSync(library, folderID): FolderSyncSheet(library: library, folderID: folderID)
        case .usage(let library): LibraryUsageSheet(library: library)
        case let .taskLinks(entry, anchor):
            if model.omniEnabled { TaskLinkSheet(model: model, entry: entry, anchor: anchor) }
        case .capture(let item, let existing, let context):
            ClippingEditor(item: item, store: model.clippings, existing: existing, context: context)
        case .clippings(let key, let focus): ClippingNotebook(store: model.clippings, current: model.current, filter: key, focus: focus)
        case .create: FolderSheet(library: nil)
        case let .selection(library, ids, label): FolderSheet(library: library, selectedIDs: ids, selectionName: label)
        case let .branch(library, folder):
            FolderSheet(library: library, selectedIDs: library.documentIDs(in: folder.id),
                        selectionName: folder.name, branchID: folder.id)
        case let .organize(library, action): OrganizationSheet(library: library, action: action)
        case let .importPreview(urls): ImportPreview(urls: urls)
        case let .openFolder(root): FolderOpeningSheet(root: root)
        case .export(let library, let selected): FolderSheet(library: library, selected: selected)
        case let .source(entry, source, query): SourceSheet(entry: entry, source: source, query: query)
        case .summary(let entry): SummarySheet(entry: entry)
        case .topic(let selection): TopicSheet(model: model, selection: selection)
        }
    }
    @ViewBuilder private var empty: some View {
        if !model.query.isEmpty {
            BlankState(symbol: "magnifyingglass", title: "没有匹配的文档", detail: "当前范围为「\(model.scopeTitle)」。")
        } else if model.scope == .saved {
            BlankState(symbol: "bookmark", title: "还没有收藏", detail: "文档右上角的书签会保存在本机。")
        } else if model.active?.mode.writable == false {
            BlankState(symbol: "folder", title: "此库暂无文档", detail: "当前为只读模式，刷新可获取文件夹中的更新。")
        } else {
            VStack(spacing: 4) {
                BlankState(symbol: "doc.on.doc", title: "从第一份资料开始", detail: AttachmentFormat.supported)
                HStack {
                    Button("导入资料…") { model.browseFiles() }
                    Button("新建笔记") { model.newDocument() }.themedPrimary()
                }
            }
        }
    }
}

private struct TopBar: View {
    @ObservedObject var model: Workspace
    @Environment(\.mistMaterial) private var material
    @Environment(\.paperStyle) private var style
    private var plain: Bool { style == .plain }

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            if let editor = model.libraryEditor {
                brand
                Divider().frame(height: MistLayout.typeSize)
                IconButton(FolderPageLayout.backIcon, LibraryArticleUI.back) { model.showDirectory() }
                if let entry = model.selected, entry.id == editor.key { readerPath(entry) }
                else { Text(verbatim: editor.tabName).lineLimit(FolderPageLayout.single).truncationMode(.middle) }
                Text(LibraryArticleUI.editing).font(.caption).foregroundStyle(Ink.secondary)
            } else if model.focus, let entry = model.selected {
                let back = Button { model.showDirectory() } label: {
                    Label("目录", systemImage: "sidebar.left")
                        .padding(.horizontal, MistLayout.buttonInset)
                        .frame(height: MistLayout.menuWidth).contentShape(Rectangle())
                }.buttonStyle(.plain).help(MistLayout.back)
                    .fixedSize()
                if plain { back.foregroundStyle(Ink.accent) } else { back.mistTools() }
                brand
                Image(systemName: "chevron.right").font(.caption2)
                FocusSwitcher(model: model, entry: entry)
            } else {
                brand
                Divider().frame(height: MistLayout.typeSize)
                if model.browsing {
                    BrowserPath(model: model)
                } else if let entry = model.selected {
                    IconButton("chevron.left", MistLayout.back) { model.showDirectory() }
                    readerPath(entry)
                } else { Text(model.scopeTitle).lineLimit(1) }
            }
            Spacer(minLength: MistLayout.gap)
            if model.reference == nil && (model.canTravel(.back) || model.canTravel(.forward)) {
                BrowseTrailButtons(model: model, inToolbar: true).buttonStyle(.plain)
            }
            if model.inProgress { ProgressView().controlSize(.small) }
            if model.libraryEditor != nil {
                Button(LibraryArticleUI.read) { model.endArticleEditing() }
                    .disabled(!model.canSwitchEditor).fixedSize()
            } else if model.browsing {
                if plain {
                    BrowserCommands(model: model).frame(height: PaperLayout.commandHeight)
                } else {
                    BrowserCommands(model: model).padding(.horizontal, MistLayout.interval)
                        .frame(height: MistLayout.menuWidth).mistTools()
                }
            } else if let entry = model.selected {
                ReaderTools(model: model, entry: entry)
            }
        }
        .padding(.leading, model.visibleEditorTabs.isEmpty ? MistLayout.lightsClearance : MistLayout.toolbarInset).padding(.trailing, MistLayout.toolbarInset)
        .font(.system(size: MistLayout.toolbarFont)).foregroundStyle(Ink.primary)
        .frame(height: plain ? PaperLayout.barHeight : (model.focus ? MistLayout.controlHeight : Desktop.toolbarHeight))
        .frame(height: plain ? PaperLayout.barHeight : (model.focus ? MistLayout.barHeight : Desktop.toolbarHeight), alignment: .top)
        .background {
            if plain { Ink.sheet }
            else if model.focus {
                Ink.paper.overlay(alignment: .top) {
                    if material != .solid {
                        // Fade the ridge inside the header. No moving artwork behind scrolled text.
                        MistCoast().frame(height: MistLayout.coastHeight)
                            .frame(height: MistLayout.barHeight, alignment: .top)
                            .mask(LinearGradient(colors: [.black, .clear],
                                startPoint: UnitPoint(x: UnitPoint.center.x, y: MistLayout.fadeStart),
                                endPoint: .bottom))
                    }
                }
            } else { Ink.chrome }
        }
    }

    @ViewBuilder private func readerPath(_ entry: Entry) -> some View {
        let library = entry.library.id
        let shelf = model.shelves.first { $0.id == library }
        let display = model.placeIcon(.library(library), defaultSymbol: shelf?.mode.placeSymbol ?? BrowserLayout.librarySymbol,
                                      defaultTint: Ink.primary)
        BrowserPlaceIcon(display: display, fallbackSymbol: BrowserLayout.librarySymbol)
        Text(shelf?.displayName ?? entry.library.name).lineLimit(FolderPageLayout.single)
        Image(systemName: FolderPageLayout.nextIcon).font(.caption2)
        if let id = entry.doc.folderID {
            let folder = model.indexes[library]?.byID[id]
            if let shelf, let folder {
                BrowserPlaceIcon(display: model.browserIcon(in: shelf, folder: folder))
            }
            Text(folder?.name ?? "文件夹").lineLimit(FolderPageLayout.single)
        } else {
            Text(entry.doc.sources.isEmpty ? "笔记" : "专题").lineLimit(FolderPageLayout.single)
        }
    }

    private var brand: some View {
        Text(Policy.displayName).font(plain ? PaperLayout.brand : .system(size: MistLayout.brandSize, weight: .semibold))
            .tracking(MistLayout.brandTracking).fixedSize()
    }
}

private struct ReaderTools: View {
    @ObservedObject var model: Workspace
    let entry: Entry
    @Environment(\.colorScheme) private var scheme
    @Environment(\.paperStyle) private var style
    private var plain: Bool { style == .plain }

    var body: some View {
        if plain {
            HStack(spacing: MistLayout.gap) {
                navigation
                Divider().frame(height: MistLayout.typeSize)
                tools
            }.fixedSize()
        } else {
            navigation.fixedSize().mistTools()
            tools.fixedSize().mistTools()
        }
    }

    private var navigation: some View {
        HStack(spacing: MistLayout.compact) {
            if model.focus {
                IconButton("chevron.left", "上一篇") { model.chooseOffset(-1) }
                IconButton("chevron.right", "下一篇") { model.chooseOffset(1) }
            }
            IconButton("list.bullet.indent", "目录与原文 ⌥⌘T") { model.readingActions.send(.outline) }
            IconButton("magnifyingglass", "文内查找 ⌘F") { model.readingActions.send(.find) }
            if !model.focus && !plain {
                IconButton("link", "属性与双向链接") { model.panel = .relations(entry) }
                IconButton("highlighter", "查看本文摘录") { model.panel = .clippings(entry.id) }
            }
        }
    }

    private var tools: some View {
        HStack(spacing: MistLayout.compact) {
            if entry.mode.writable {
                Button { model.editCurrentArticle(entry) } label: {
                    Label(LibraryArticleUI.edit, systemImage: "pencil").fixedSize()
                }.help(LibraryArticleUI.editHelp)
            }
            let saved = model.local.favorites.contains(entry.id)
            IconButton(saved ? "bookmark.fill" : "bookmark", saved ? "取消收藏" : "收藏文档", active: saved) {
                model.toggleStar(entry.id)
            }
            typography.disabled(model.inProgress || model.panel != nil)
            if !plain {
                let dark = scheme == .dark
                IconButton(dark ? MistLayout.sunlight : MistLayout.moon, dark ? MistLayout.toLight : MistLayout.toDark) {
                    model.appearance.tone = dark ? .light : .dark
                }.disabled(model.inProgress || model.panel != nil)
            }
            IconButton(model.focus ? "rectangle.split.3x1" : "rectangle.center.inset.filled",
                       model.focus ? "三栏浏览 ⇧⌘F" : "专注阅读 ⇧⌘F", active: model.focus) { model.preferFocus(!model.focus) }
            operations
        }
    }

    private var typography: some View {
        Menu {
            Toggle("宋体阅读", isOn: $model.serif)
            Picker("字号", selection: Binding(get: { model.local.size }, set: { value in model.update { $0.size = value } })) {
                ForEach(ReadingSize.allCases, id: \.self) { value in Text("\(value.rawValue) pt").tag(value) }
            }
            Divider()
            DocumentThemeOptions(model: model)
            Picker(MistLayout.title, selection: $model.appearance.tone) {
                ForEach(MistAppearance.Tone.allCases, id: \.self) { tone in Text(tone.title).tag(tone) }
            }
            PaperStyleOptions(model: model)
            if !plain { Toggle(MistLayout.glass, isOn: $model.appearance.glass) }
        } label: {
            Text("Aa").font(.system(size: MistLayout.typeSize, design: .serif)).frame(width: MistLayout.menuWidth)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("阅读排版与外观")
            .accessibilityLabel("阅读排版与外观")
    }

    private var operations: some View {
        Menu {
            if model.focus || plain {
                Button("属性与双向链接…") { model.panel = .relations(entry) }
                Button("查看本文摘录…") { model.panel = .clippings(entry.id) }
                Divider()
            }
            Button(PlanPolicy.planSelection) { model.planDocument(entry) }.disabled(model.inProgress)
            if model.omniEnabled { Button(TaskLinkPolicy.menu) { model.showTaskLinks(entry) }.disabled(model.inProgress) }
            if entry.doc.sources.contains(where: \.supportsRecognition) {
                Button(OCRLayout.menu) { model.panel = .recognition(.document(entry.id)) }
            }
            DocumentPinButton(model: model, key: entry.id)
            Button("存为模板…") { model.panel = .templates(entry) }
            Button("复制文档链接") {
                FilePanels.copy(entry.id.link)
                model.notify("已复制纸屿回链")
            }
            Button("复制正文") { FilePanels.copy(entry.doc.body); model.notify("已复制正文") }.disabled(entry.doc.body.isEmpty)
            if entry.mode != .example { Button("版本历史…") { model.panel = .history(entry) } }
            if entry.mode.writable { Button("用 Codex 整理摘要…") { model.panel = .summary(entry) } }
            Divider()
            Button("分享文档或知识库…") { model.panel = .export(entry.library, selected: entry.doc.id) }
            Button("在访达中显示知识库") { NSWorkspace.shared.activateFileViewerSelecting([entry.library.root]) }
            if entry.mode.writable {
                Divider()
                Button("移除文档…", role: .destructive) { model.removal = entry }
            }
        } label: { Image(systemName: "ellipsis.circle").frame(width: MistLayout.menuWidth) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("文档操作").accessibilityLabel("文档操作")
    }
}
