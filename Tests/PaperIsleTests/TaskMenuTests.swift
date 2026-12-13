import AppKit
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct TaskMenuTests {
    private enum Sample {
        static let capture = "摘录所选文字…"
        static let plan = "加入计划…"
        static let task = "创建或关联 OmniFocus 任务…"
        static let original = "复制"
        static let first = "校对𠮷字"
        static let second = "确认交付"
        static let singleClick = 1
    }

    @Test("阅读右键菜单只对连续选区提供操作，加入计划、创建任务与摘录分别回传原文范围")
    func readingSelection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let document = Document(title: "测试文档", body: "起始𠀀 \(Sample.first)，然后\(Sample.second)。")
        let library = Library(id: UUID(), name: "测试库", revision: UUID(), root: root, documents: [document])
        let session = ReadingSession(entry: Entry(library: library, mode: .readOnly, doc: document),
                                     history: ReadingHistory(file: root.appending(path: ReadingPolicy.historyName)))
        let format = ReadingFormat(size: .regular, serif: false, focus: false, dark: false)
        let scroll = PageScrollView()
        let view = NSTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        scroll.documentView = view
        let coordinator = ReadingText.Coordinator()
        coordinator.attach(scroll, view)
        defer { ReadingText.dismantleNSView(scroll, coordinator: coordinator) }
        var captures = [NSRange]()
        var tasks = [NSRange]()
        var plans = [NSRange]()
        coordinator.update(session: session, format: format, action: { _ in },
                           capture: { captures.append($0) }, createTask: { tasks.append($0) },
                           planSelection: { plans.append($0) })

        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                   timestamp: .zero, windowNumber: .zero, context: nil,
                                                   eventNumber: .zero, clickCount: Sample.singleClick, pressure: .zero))
        func menu() throws -> NSMenu {
            let original = NSMenu()
            original.addItem(withTitle: Sample.original, action: nil, keyEquivalent: "")
            return try #require(coordinator.textView(view, menu: original, for: event, at: view.selectedRange().location))
        }
        // The command-line test runner has no application responder chain.
        // Dispatch only to the coordinator explicitly installed by the menu.
        func invoke(_ item: NSMenuItem) throws {
            try #require(item.target === coordinator)
            let selector = try #require(item.action)
            try #require(coordinator.responds(to: selector))
            _ = coordinator.perform(selector)
        }

        // Resolve UTF-16 offsets in the rendered page, which also contains the reader header.
        let text = view.string as NSString
        let first = text.range(of: Sample.first)
        let second = text.range(of: Sample.second)
        try #require(first.location != NSNotFound && second.location != NSNotFound)
        view.setSelectedRange(first)
        let selected = try menu()
        let commands = selected.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(commands == [Sample.capture, Sample.plan, Sample.task, Sample.original])
        let plan = try #require(selected.item(withTitle: Sample.plan))
        try invoke(plan)
        #expect(plans == [first] && captures.isEmpty && tasks.isEmpty)
        let task = try #require(selected.item(withTitle: Sample.task))
        let capture = try #require(selected.item(withTitle: Sample.capture))
        try invoke(task)
        #expect(tasks == [first])
        #expect(captures.isEmpty)
        try invoke(capture)
        #expect(captures == [first])
        #expect(tasks == [first])

        view.setSelectedRange(NSRange(location: first.location, length: .zero))
        #expect(try menu().items.map(\.title) == [Sample.original])
        let ranges = [NSValue(range: first), NSValue(range: second)]
        view.selectedRanges = ranges
        try #require(view.selectedRanges == ranges)
        #expect(try menu().items.map(\.title) == [Sample.original])
        try invoke(task)
        try invoke(plan)
        #expect(plans == [first] && tasks == [first])

        // A reader without task integration still has a functioning clipping command.
        coordinator.update(session: session, format: format, action: { _ in }, capture: { captures.append($0) })
        view.setSelectedRange(second)
        let original = try menu()
        #expect(original.item(withTitle: Sample.task) == nil)
        #expect(original.item(withTitle: Sample.plan) == nil)
        let remaining = try #require(original.item(withTitle: Sample.capture))
        try invoke(remaining)
        #expect(captures == [first, second])
        #expect(tasks == [first])
    }
}
