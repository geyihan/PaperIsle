import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("菜单栏摘要的显示边界")
struct CaptureMenuViewTests {
    private enum Sample {
        static let title = "示例", task = "核对项目进度"
        static let issue = "全局快捷键已被占用。可从菜单栏快速捕获。"
    }

    private final class Counter {
        var built = false

        func make() -> Text {
            built = true
            return Text(verbatim: Sample.task)
        }
    }

    /// The hosting window never appears on the user's screen or registers
    /// a status item. Laying out disabled content must not call its builder.
    private func layout(_ content: some View) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: content)
        let size = CaptureMenuView.panelSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        #expect(!window.isVisible)
        #expect(host.fittingSize == size)
    }

    @Test("摘要关闭时不创建内容，开关与快捷键冲突提示不改变弹层尺寸")
    func menuLayout() {
        for enabled in [false, true] {
            let probe = Counter()
            let content = CaptureMenuChrome(title: Sample.title, shortcut: GlobalCaptureShortcut.label,
                issue: enabled ? Sample.issue : nil, shortcutEnabled: .constant(enabled),
                showSummary: .constant(enabled), capture: {}, openMain: {}, quit: {}) {
                probe.make()
            }
            layout(content)
            #expect(probe.built == enabled)
        }
    }

    @Test("工作区未就绪时，即使已选择显示摘要也不能提前读取本机计划")
    func unopenedWorkspace() throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = CaptureController(defaults: defaults, shortcut: .init(install: { _ in
            Issue.record("仅显示弹层时不能注册全局快捷键")
            throw GlobalCaptureShortcut.Failure.unavailable
        }))
        defer { controller.shutdown() }
        controller.showSummary = true
        try #require(!model.calendarWorkspaceReady)
        layout(CaptureMenuView(model: model, controller: controller))

        // A store initialized by the popover would still hold the old empty revision.
        let record = PlanItem(title: Sample.task)
        try PlanStore(home: home).save(record, replacing: nil)
        #expect(model.plans.items == [record])
    }
}
