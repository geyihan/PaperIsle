import AppKit
import Carbon.HIToolbox
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("全局快速捕获入口")
struct GlobalCaptureShortcutTests {
    private typealias Shortcut = GlobalCaptureShortcut
    private enum Sample {
        static let title = "捕获测试", text = "未保存的输入", other = "再次唤起"
        static let size = CGSize(width: 480, height: 270)
        static let closeCode = UInt16(kVK_ANSI_W), cancelCode = UInt16(kVK_Escape)
        static let escape = "\u{1B}"
    }

    /// Tests exercise the entire controller lifetime without registering a
    /// real shortcut or reading input from outside the test window.
    @MainActor
    private final class Driver {
        var callbacks: [Shortcut.Callback] = []
        var releases = Int.zero
        var failure: Shortcut.Failure?

        func install(_ callback: @escaping Shortcut.Callback) throws -> Shortcut.Callback {
            callbacks.append(callback)
            if let failure { throw failure }
            return { [weak self] in self?.releases += 1 }
        }
    }

    @Test("初始关闭、重复注册只更新动作，停用或换代后旧按键不可触发")
    func registration() throws {
        let driver = Driver()
        let shortcut = Shortcut(install: driver.install)
        var first = Int.zero, latest = Int.zero
        #expect(driver.callbacks.isEmpty && !shortcut.isRegistered && shortcut.issue == nil)
        #expect(shortcut.start { first += 1 })
        #expect(shortcut.start { latest += 1 })
        #expect(driver.callbacks.count == 1 && shortcut.isRegistered)
        let previous = try #require(driver.callbacks.first)
        previous()
        #expect(first == .zero && latest == 1)
        shortcut.stop()
        shortcut.stop()
        previous()
        #expect(!shortcut.isRegistered && driver.releases == 1 && latest == 1)
        #expect(shortcut.start { first += 1 })
        previous()
        #expect(latest == 1 && first == .zero)
        let active = try #require(driver.callbacks.last)
        active()
        #expect(first == 1)
        shortcut.stop()
        #expect(driver.releases == 2)
    }

    @Test("系统占用和不可用时可见失败，失败后的重试不保留旧动作")
    func conflict() throws {
        let driver = Driver()
        let shortcut = Shortcut(install: driver.install)
        var hits = Int.zero
        driver.failure = .occupied
        #expect(!shortcut.start { hits += 1 })
        let conflict = try #require(shortcut.issue)
        driver.failure = .unavailable
        #expect(!shortcut.start { hits += 1 })
        #expect(shortcut.issue != nil && shortcut.issue != conflict)
        #expect(!shortcut.isRegistered && driver.releases == .zero)
        driver.failure = nil
        #expect(shortcut.start { hits += 1 })
        #expect(shortcut.isRegistered && shortcut.issue == nil)
        for callback in driver.callbacks { callback() }
        #expect(hits == 1)
        shortcut.stop()
    }

    @Test("释放入口时自动注销，遗留系统回调不再唤起窗口")
    func release() {
        let driver = Driver()
        var hits = Int.zero
        var shortcut: Shortcut? = Shortcut(install: driver.install)
        let released = { [weak shortcut] in shortcut == nil }
        shortcut?.start { hits += 1 }
        shortcut = nil
        #expect(released() && driver.releases == 1)
        driver.callbacks.first?()
        #expect(hits == .zero)
    }

    @Test("重复唤起保留内容，红钮、退出键和关闭快捷键交给草稿处理")
    func panel() throws {
        let controller = GlobalCapturePanel()
        defer { controller.dismiss() }
        var requests = Int.zero
        let window = try #require(controller.windowForPresentation(
            title: Sample.title, size: Sample.size, onCancel: { requests += 1 }
        ) { Text(Sample.text) })
        let host = try #require(window.contentViewController)
        let again = controller.windowForPresentation(title: Sample.title, size: Sample.size,
                                                      onCancel: {}) { Text(Sample.other) }
        #expect(again === window && again?.contentViewController === host)
        #expect(!controller.isVisible && window.styleMask.contains(.nonactivatingPanel))
        #expect(window.canBecomeKey && !window.canBecomeMain && !window.hidesOnDeactivate)
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(window.collectionBehavior.contains(.canJoinAllSpaces))
        window.performClose(nil)
        let close = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: .zero,
            windowNumber: window.windowNumber, context: nil, characters: TabPolicy.closeKey,
            charactersIgnoringModifiers: TabPolicy.closeKey, isARepeat: false, keyCode: Sample.closeCode))
        #expect(window.performKeyEquivalent(with: close))
        let cancel = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: .zero,
            windowNumber: window.windowNumber, context: nil, characters: Sample.escape,
            charactersIgnoringModifiers: Sample.escape, isARepeat: false, keyCode: Sample.cancelCode))
        window.sendEvent(cancel)
        #expect(requests == 3 && controller.window === window && window.contentViewController === host)
        controller.dismiss()
        #expect(controller.window == nil && !controller.isVisible)
        #expect(requests == 3)
    }

    @Test("无效窗口标题和异常尺寸不能创建窗口")
    func invalidPanel() {
        let controller = GlobalCapturePanel()
        let badSizes = [CGSize.zero, CGSize(width: CGFloat.nan, height: Sample.size.height),
                        CGSize(width: Sample.size.width, height: CGFloat.infinity)]
        for size in badSizes {
            let window = controller.windowForPresentation(title: Sample.title, size: size, onCancel: {}) {
                Text(Sample.text)
            }
            #expect(window == nil)
        }
        let window = controller.windowForPresentation(title: Sample.escape, size: Sample.size, onCancel: {}) {
            Text(Sample.text)
        }
        #expect(window == nil && controller.window == nil)
    }
}
