import AppKit
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@Suite("全局界面风格")
struct PaperThemeTests {
    @Test("首次使用简白，旧设置和损坏的单个选项保持雾青与其他偏好")
    func migration() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let fresh = try LocalState.read(from: url)
        #expect(fresh.appearance?.style == .plain && fresh.appearance?.outline == true)
        let sample = LocalState(serif: true, focusSerif: false, lastFocus: true, size: .extraLarge)
        try sample.save(to: url)
        let loaded = try LocalState.read(from: url)
        #expect((loaded.appearance ?? .init()).style == .mist)
        var content = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let fields: [[String: Any]] = [
            ["tone": "dark", "glass": false],
            ["tone": "dark", "style": "unsupported", "glass": false, "outline": -1],
            ["tone": "dark", "style": ["invalid"], "glass": false, "outline": NSNull()]
        ]
        for field in fields {
            content["appearance"] = field
            try JSONSerialization.data(withJSONObject: content).write(to: url)
            let state = try LocalState.read(from: url)
            let appearance = try #require(state.appearance)
            #expect(appearance.tone == .dark && !appearance.glass && appearance.outline)
            #expect(appearance.style == .mist)
            #expect(state.serif && state.focusSerif == false && state.size == .extraLarge)
        }
    }

    @Test("主题、明暗、玻璃与常驻目录选项分别保存，来回切换不会丢失偏好")
    func roundTrip() throws {
        for style in PaperStyle.allCases {
            for tone in MistAppearance.Tone.allCases {
                for glass in [true, false] {
                    for outline in [true, false] {
                        var appearance = MistAppearance()
                        appearance.style = style
                        appearance.tone = tone
                        appearance.glass = glass
                        appearance.outline = outline
                        let data = try JSONEncoder().encode(appearance)
                        let value = try JSONDecoder().decode(MistAppearance.self, from: data)
                        #expect(value == appearance)
                    }
                }
            }
        }
    }

    @Test("窄窗口、无章节、手动关闭及无效尺寸都不占用目录列")
    func responsive() {
        let minimum = PaperReading.requiredWidth
        for width in [CGFloat.nan, .infinity, -.infinity, .zero, minimum.nextDown, Desktop.minSize.width] {
            #expect(!PaperReading.showsOutline(style: .plain, width: width, enabled: true, count: 2))
        }
        for width in [minimum, Desktop.launchSize.width, PaperReading.spread] {
            #expect(PaperReading.showsOutline(style: .plain, width: width, enabled: true, count: 2))
            #expect(!PaperReading.showsOutline(style: .plain, width: width, enabled: false, count: 2))
            #expect(!PaperReading.showsOutline(style: .mist, width: width, enabled: true, count: 2))
            #expect(!PaperReading.showsOutline(style: .plain, width: width, enabled: true, count: .zero))
        }
    }

    @Test("主题颜色按窗口环境独立解析，SwiftUI 与 AppKit 的文本颜色相符")
    @MainActor func isolatedColors() throws {
        for (scheme, name) in [(ColorScheme.light, NSAppearance.Name.aqua), (.dark, .darkAqua)] {
            var mist = EnvironmentValues()
            mist.colorScheme = scheme
            var plain = mist
            plain.paperStyle = .plain
            #expect(Ink.primary.resolve(in: mist) != Ink.primary.resolve(in: plain))
            #expect(Ink.paper.resolve(in: plain) == Ink.sheet.resolve(in: plain))
            #expect(Ink.paper.resolve(in: mist) != Ink.sheet.resolve(in: mist))
            let appearance = try #require(NSAppearance(named: name))
            for environment in [mist, plain] {
                for swatch in [Ink.primary, Ink.accent, Ink.secondary, Ink.sheet, Ink.edge, Ink.selected,
                               Ink.completion, Ink.completionTrack] {
                    let color = Ink.native(swatch, style: environment.paperStyle)
                    let expected = swatch.resolve(in: environment)
                    var output: NSColor?
                    appearance.performAsCurrentDrawingAppearance { output = color.usingColorSpace(.sRGB) }
                    let rgb = try #require(output)
                    let tolerance = 1 / CGFloat(UInt8.max)
                    #expect(abs(rgb.redComponent - CGFloat(expected.red)) < tolerance)
                    #expect(abs(rgb.greenComponent - CGFloat(expected.green)) < tolerance)
                    #expect(abs(rgb.blueComponent - CGFloat(expected.blue)) < tolerance)
                }
            }
        }
    }
}

@MainActor
struct PaperReadingTests {
    private let phrase = "𠮷字的定位"
    private func sample() -> Entry {
        let body = "\(phrase)\n\n## 同名\n\n第一段\n\n### 子段\n\n第二段\n\n## 同名\n\n参见 [[记录]]"
        let other = Document(title: "记录", body: "关键词")
        let document = Document(title: "阅读校对", body: body, references: [other.title: other.id])
        let library = Library(id: UUID(), name: "测试", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [document, other])
        return Entry(library: library, mode: .readOnly, doc: document)
    }

    @Test func duplicateHeadingsUseUTF16LocationsAndRespectEndOfScroll() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = ReadingSession(entry: sample(), history: ReadingHistory(file: file))
        let page = session.page
        try #require(page.outline.count == 3)
        let first = page.outline[0], second = page.outline[1], last = page.outline[2]
        #expect(first.label == last.label && first.id != last.id)
        #expect(page.sectionID(at: .zero) == first.id)
        #expect(page.sectionID(at: -1) == nil && page.sectionID(at: .max) == nil)
        #expect(page.sectionID(at: second.id - 1) == first.id)
        #expect(page.sectionID(at: second.id) == second.id)
        #expect(page.sectionID(at: page.end) == last.id)
        session.scrolled(to: second.id, progress: 0.4)
        #expect(session.activeSection == second.id)
        session.scrolled(to: second.id, progress: 1)
        #expect(session.activeSection == last.id)
        session.scrolled(to: first.id, progress: 1, jumpTarget: second.id)
        #expect(session.activeSection == second.id)
        session.scrolled(to: -1, progress: .nan)
        #expect(session.activeSection == second.id)
    }

    @Test func headerActionsAndDividersNeverModifyReadingRangesOrLinks() throws {
        let page = ReadingPage(entry: sample(), sourceID: nil)
        let title = try #require(page.runs.first { $0.style == .title })
        let link = try #require(page.documentLinks.first)
        for size in ReadingSize.allCases {
            let plain = ReadingFormat(size: size, serif: false, focus: true, dark: false, style: .plain, hasActions: true)
            let old = ReadingFormat(size: size, serif: false, focus: true, dark: false)
            let text = plain.render(page)
            let style = try #require(text.attribute(.paragraphStyle, at: title.range.location, effectiveRange: nil) as? NSParagraphStyle)
            #expect(style.alignment == .left && style.paragraphSpacing >= PaperLayout.actionHeight)
            #expect(!plain.sharesTypesetting(with: old))
            #expect(text.string == page.text && old.render(page).string == text.string)
            #expect(text.attribute(.link, at: link.range.location, effectiveRange: nil) != nil)
            #expect(page.link(at: link.range.location) == .document(link.key))
        }
    }

    @Test func reflowRestoresTheOriginalViewportAfterTogglingThemeAndOutline() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = ReadingSession(entry: sample(), history: ReadingHistory(file: file))
        let tolerance: CGFloat = 1
        let height = Desktop.minSize.height / 4
        let full = NSSize(width: Desktop.launchSize.width, height: height)
        let compact = NSSize(width: PaperReading.spread - PaperReading.outerInset - PaperReading.contentsWidth,
                             height: height)
        let scroll = PageScrollView(frame: NSRect(origin: .zero, size: full))
        let view = ReadingBodyView(frame: scroll.bounds)
        view.isEditable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        let coordinator = ReadingText.Coordinator()
        coordinator.attach(scroll, view)
        defer { ReadingText.dismantleNSView(scroll, coordinator: coordinator) }
        func layout(_ style: PaperStyle, size: NSSize) async {
            let format = ReadingFormat(size: .regular, serif: style == .mist, focus: true, dark: false,
                                       style: style, hasActions: style == .plain)
            coordinator.update(session: session, format: format, action: { _ in }, capture: { _ in })
            scroll.setFrameSize(size)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        await layout(.mist, size: full)
        scroll.contentView.scroll(to: NSPoint(x: .zero, y: height))
        scroll.reflectScrolledClipView(scroll.contentView)
        let original = scroll.contentView.bounds.minY
        try #require(original > .zero)
        await layout(.plain, size: compact)
        let withContents = scroll.contentView.bounds.minY
        try #require(withContents > .zero)
        await layout(.plain, size: full)
        #expect(scroll.contentView.bounds.minY == withContents)
        await layout(.plain, size: compact)
        #expect(scroll.contentView.bounds.minY == withContents)
        await layout(.mist, size: full)
        #expect(abs(scroll.contentView.bounds.minY - original) <= tolerance)
        session.go(to: .zero)
        await layout(.mist, size: full)
        #expect(scroll.contentView.bounds.minY == .zero)
    }

    @Test func themeSwitchPreservesSelectionAndTheSameTextView() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = ReadingSession(entry: sample(), history: ReadingHistory(file: file))
        let scroll = PageScrollView(), view = ReadingBodyView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        scroll.documentView = view
        let coordinator = ReadingText.Coordinator()
        coordinator.attach(scroll, view)
        defer { ReadingText.dismantleNSView(scroll, coordinator: coordinator) }
        let range = (session.page.text as NSString).range(of: phrase)
        try #require(range.location != NSNotFound)
        for style in [PaperStyle.mist, .plain, .mist, .plain] {
            let format = ReadingFormat(size: .regular, serif: style == .mist, focus: true, dark: false, style: style)
            coordinator.update(session: session, format: format, action: { _ in }, capture: { _ in })
            if view.selectedRange().length == .zero && style == .mist && session.selectedText == nil {
                view.setSelectedRange(range)
                session.selectedText = range
            }
            #expect(view.selectedRange() == range)
            #expect(view.string == session.page.text)
        }
    }
}
