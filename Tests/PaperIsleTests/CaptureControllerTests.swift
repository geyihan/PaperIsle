import AppKit
import Testing
@testable import PaperIsle

@MainActor
@Suite("快速捕获的应用生命周期")
struct CaptureControllerTests {
    private enum Sample {
        static let body = "仍在编辑的本机想法"
        static let once = 1
    }

    @MainActor
    private final class Key {
        var installs = Int.zero
        var releases = Int.zero
        var fail = false
        func register(_ action: @escaping GlobalCaptureShortcut.Callback) throws -> GlobalCaptureShortcut.Callback {
            installs += Sample.once
            if fail { throw GlobalCaptureShortcut.Failure.occupied }
            return { [weak self] in self?.releases += Sample.once }
        }
    }

    @Test("暂存其他标签期间的捕获输入不在退出确认范围内")
    func lateCaptureCancelsQuit() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let draft = QuickCaptureDraft()
            let empty = draft.exitCheck()
            #expect(empty())
            draft.text = Sample.body
            #expect(!empty())
            #expect(model.editorTermination(NSApplication.shared, validateCapture: empty) == .terminateCancel)
            let pending = draft.exitCheck()
            #expect(pending())
            draft.kind = .task
            #expect(!pending())
        }
    }

    @Test("默认不驻留，手动开启可持久化，重开主窗口不重复注册，退出时注销")
    func optIn() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let name = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let key = Key()
            let controller = CaptureController(defaults: defaults, shortcut: .init(install: key.register))
            let delegate = AppDelegate()
            delegate.workspace = model
            delegate.capture = controller
            controller.connect(model) {}
            #expect(!controller.menuEnabled && !controller.shortcutEnabled && !controller.showSummary)
            #expect(!controller.staysRunning && key.installs == .zero)
            #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
            controller.shortcutEnabled = true
            controller.connect(model) {}
            #expect(controller.staysRunning && key.installs == Sample.once)
            #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
            controller.showSummary = true
            controller.shutdown()
            #expect(key.releases == Sample.once && !controller.staysRunning)
            let reopened = CaptureController(defaults: defaults, shortcut: .init(install: key.register))
            #expect(reopened.shortcutEnabled && reopened.showSummary && !reopened.staysRunning)
            #expect(!reopened.menuEnabled)
            reopened.connect(model) {}
            #expect(reopened.staysRunning)
            reopened.shortcutEnabled = false
            #expect(!reopened.staysRunning && key.releases == key.installs)
            reopened.shutdown()
        }
    }

    @Test("全局热键冲突不导致无入口驻留，停用和重试保留输入")
    func registrationConflict() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let name = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let key = Key()
            key.fail = true
            let controller = CaptureController(defaults: defaults, shortcut: .init(install: key.register))
            controller.connect(model) {}
            defer { controller.shutdown() }
            controller.draft.text = Sample.body
            controller.shortcutEnabled = true
            #expect(controller.shortcutIssue != nil && !controller.staysRunning)
            controller.shortcutEnabled = false
            key.fail = false
            controller.shortcutEnabled = true
            #expect(controller.shortcutIssue == nil && controller.staysRunning)
            #expect(controller.draft.hasInput && controller.draft.text == Sample.body)
        }
    }
}
