import AppKit
import Testing
@testable import PaperIsle

@Suite("计划中心行内输入与键盘操作")
struct InlineTaskFieldTests {
    private enum Command {
        static let enter = #selector(NSResponder.insertNewline(_:))
        static let indent = #selector(NSResponder.insertTab(_:))
        static let outdent = #selector(NSResponder.insertBacktab(_:))
        static let cancel = #selector(NSResponder.cancelOperation(_:))
        static let copy = #selector(NSText.copy(_:))
        static let keys = [enter, indent, outdent, cancel]
    }

    private func action(_ selector: Selector, _ flags: NSEvent.ModifierFlags = [],
                        composing: Bool = false, repeated: Bool = false) -> InlineTaskKey? {
        InlineTaskKey.action(selector, modifiers: flags, composing: composing, repeated: repeated)
    }

    @Test("回车接续同级，命令回车结束，Esc 取消本行")
    func enter() {
        #expect(action(Command.enter) == .next)
        #expect(action(Command.enter, .command) == .finish)
        #expect(action(Command.enter, [.command, .numericPad]) == .finish)
        #expect(action(Command.cancel) == .cancel)
    }

    @Test("Tab 缩进，两种反向 Tab 事件均能提升一级")
    func indentation() {
        #expect(action(Command.indent) == .indent)
        #expect(action(Command.indent, .shift) == .outdent)
        #expect(action(Command.outdent, .shift) == .outdent)
        #expect(action(Command.outdent) == .outdent)
    }

    @Test("输入法组词期间按键留给系统，按住回车不重复提交")
    func composition() {
        for key in Command.keys {
            #expect(action(key, composing: true) == nil)
            #expect(action(key, repeated: true) == .consume)
        }
        #expect(action(Command.enter, .command, composing: true) == nil)
        #expect(action(Command.enter, .command, repeated: true) == .consume)
    }

    @Test("切换标签和复制等系统操作不触发行内命令")
    func unrelated() {
        #expect(action(Command.enter, .option) == nil)
        #expect(action(Command.enter, [.command, .shift]) == nil)
        #expect(action(Command.indent, .control) == nil)
        #expect(action(Command.outdent, [.control, .shift]) == nil)
        #expect(action(Command.copy, .command) == nil)
    }
}
