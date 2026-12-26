import AppKit
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("导航与文档标签点击区域")
struct NavigationTargetTests {
    private enum Sample {
        static let target: CGFloat = 28
        static let edge: CGFloat = 2
        static let titles = ["阅读笔记", "开发记录", "阅读笔记"]
        static let library = "示例"
        static let edit = "未保存的编辑"
        static let label = "项目讨论"
        static let screenOffset: CGFloat = -20_000
    }

    @Test("优先显示完整标签，空间不足时保留可读宽度和关闭区域")
    func fittingTabs() {
        let count = Sample.titles.count
        let spacing = TabLayout.gap * CGFloat(count - 1) + TabLayout.rule * 2
        let middle = (TabLayout.minimumWidth + TabLayout.tabWidth) / 2
        let available = middle * CGFloat(count) + spacing
        #expect(TabLayout.width(available: available, count: count) == middle)
        #expect(TabLayout.width(available: available, count: 1) == TabLayout.tabWidth)
        #expect(TabLayout.width(available: available, count: .max) == middle)
        #expect(TabLayout.width(available: Sample.target, count: count) == TabLayout.minimumWidth)
        for invalid: CGFloat in [.zero, -.infinity, .infinity, .nan] {
            #expect(TabLayout.width(available: invalid, count: count) == TabLayout.tabWidth)
        }
        #expect(TabLayout.width(available: available, count: .zero) == TabLayout.tabWidth)
        #expect(TabLayout.minimumWidth - TabLayout.close >= Sample.target)
        #expect(TabLayout.close >= Sample.target)
        #expect(TabLayout.bodyHeight >= Sample.target && TabLayout.bodyHeight <= EditorTabBar.height)
        #expect(SidebarLayout.disclosureWidth >= Sample.target && SidebarLayout.rowHeight >= Sample.target)
    }

    @Test("保留标签选择器位置，窄窗口不会把分组压成只有计数的按钮")
    func groupShortcuts() {
        let bucket = PlanBucket(id: Sample.label, label: Sample.label, path: Sample.label, count: 1)
        for plain in [false, true] {
            let spacing = plain ? PlannerLayout.Plain.filterSpacing : MistLayout.gap
            func visible(_ width: CGFloat, _ withChooser: Bool) -> Int {
                PlanProjectStrip.limit(for: [bucket], selected: [], width: width, spacing: spacing,
                                       plain: plain, group: .tag, showTags: withChooser)
            }
            let narrow = PlannerLayout.filterWidth
            #expect(visible(narrow, false) == 1)
            #expect(visible(narrow, true) == 0)
            #expect(visible(PlannerLayout.pickerWidth, true) == 1)
        }
    }

    @Test("原生分段控件服从系统大号尺寸，图标标签具有完整点击区域")
    func nativeSizes() {
        _ = NSApplication.shared
        let picker = Picker(Sample.library, selection: .constant(WritingMode.live)) {
            ForEach(WritingMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        let expected = NSHostingView(rootView: picker.pickerStyle(.segmented).labelsHidden().controlSize(.large))
        let actual = NSHostingView(rootView: picker.navigationSegments())
        #expect(actual.fittingSize == expected.fittingSize)
        let icon = NSHostingView(rootView: Image(systemName: TabLayout.addIcon).navigationTarget())
        #expect(icon.fittingSize.width >= Sample.target && icon.fittingSize.height >= Sample.target)
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    @Test("实点同名标签两端、返回知识库和关闭边缘，保留未保存内容")
    func hitRegions() throws {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let documents = Sample.titles.map { Document(title: $0, body: "") }
        let library = Library(id: UUID(), name: Sample.library, revision: UUID(), root: home, documents: documents)
        let tabs = documents.map { EditorSession(library: library, document: $0, files: []) }
        for tab in tabs { model.tabState.open(tab) }
        let first = try #require(tabs.first)
        let last = try #require(tabs.last)
        let frame = CGRect(x: .zero, y: .zero, width: Desktop.minSize.width, height: EditorTabBar.height)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.close() }
        let host = NSHostingView(rootView: EditorTabBar(model: model))
        host.frame = frame
        window.contentView = host
        // AppKit only routes mouse events to ordered windows. Send them directly to this
        // transparent, offscreen window without activating the app or posting global events.
        window.setFrameOrigin(CGPoint(x: Sample.screenOffset, y: Sample.screenOffset))
        window.alphaValue = .zero
        window.orderBack(nil)
        window.layoutIfNeeded()
        func viewport() throws -> CGRect {
            let scroll = try #require(scrollView(in: host))
            return scroll.convert(scroll.bounds, to: nil)
        }
        func click(_ x: CGFloat, _ y: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: .zero, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
        }
        let area = try viewport()
        let left = area.minX + TabLayout.rule
        let split = left + TabLayout.width(available: area.width, count: tabs.count) - TabLayout.close
        #expect(model.editors.tabHits.tab(at: CGPoint(x: left + Sample.edge, y: area.midY), in: window) == first.id)
        #expect(model.editors.tabHits.tab(at: CGPoint(x: split + Sample.edge, y: area.midY), in: window) == first.id)
        #expect(model.editors.tabHits.tab(at: CGPoint(x: area.minX - Sample.edge, y: area.midY), in: window) == nil)
        let stride = TabLayout.width(available: area.width, count: tabs.count) + TabLayout.gap
        for (index, tab) in tabs.enumerated() {
            let origin = left + CGFloat(index) * stride
            #expect(model.editors.tabHits.tab(at: CGPoint(x: origin + Sample.edge, y: area.midY), in: window) == tab.id)
            #expect(model.editors.tabHits.tab(at: CGPoint(x: origin - Sample.edge, y: area.midY), in: window) == nil)
        }
        try click(left + Sample.edge, area.minY + Sample.edge)
        #expect(model.activeEditorID == first.id)
        model.activateEditor(nil)
        window.layoutIfNeeded()
        #expect(try viewport() == area)
        try click(split - Sample.edge, area.maxY - Sample.edge)
        #expect(model.activeEditorID == first.id && model.editorTabs.count == tabs.count)
        try click(split + Sample.edge, area.minY + Sample.edge)
        #expect(!model.editorTabs.contains(where: { $0.id == first.id }))
        #expect(model.editorTabs.contains(where: { $0.id == last.id }))
        let next = try #require(model.editorTabs.first)
        next.input.body = Sample.edit
        let right = left + TabLayout.width(available: area.width, count: model.editorTabs.count)
        try click(right - Sample.edge, area.maxY - Sample.edge)
        #expect(model.closingEditor === next)
        #expect(model.activeEditor?.input.body == Sample.edit)
    }
}
