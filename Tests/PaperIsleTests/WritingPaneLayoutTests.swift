import Foundation
import Testing
@testable import PaperIsle

struct WritingPaneLayoutTests {
    static let invalidWidths: [CGFloat] = [-500, -0.0, 0, .nan, .infinity, -.infinity]

    @Test func clampedHandlesBoundsAndNonFiniteValues() {
        #expect(WritingPaneLayout.clamped(-100) == WritingPaneLayout.minimumWidth)
        #expect(WritingPaneLayout.clamped(0) == WritingPaneLayout.minimumWidth)
        #expect(WritingPaneLayout.clamped(189.5) == WritingPaneLayout.minimumWidth)
        #expect(WritingPaneLayout.clamped(190) == 190)
        #expect(WritingPaneLayout.clamped(230) == 230)
        #expect(WritingPaneLayout.clamped(275.5) == 275.5)
        #expect(WritingPaneLayout.clamped(340) == 340)
        #expect(WritingPaneLayout.clamped(340.5) == WritingPaneLayout.maximumWidth)
        #expect(WritingPaneLayout.clamped(10_000) == WritingPaneLayout.maximumWidth)
        #expect(WritingPaneLayout.clamped(.greatestFiniteMagnitude) == WritingPaneLayout.maximumWidth)
        #expect(WritingPaneLayout.clamped(-.greatestFiniteMagnitude) == WritingPaneLayout.minimumWidth)
        #expect(WritingPaneLayout.clamped(.nan) == WritingPaneLayout.defaultWidth)
        #expect(WritingPaneLayout.clamped(.infinity) == WritingPaneLayout.defaultWidth)
        #expect(WritingPaneLayout.clamped(-.infinity) == WritingPaneLayout.defaultWidth)
    }

    @Test(arguments: invalidWidths)
    func invalidWidthsNormalizeToZero(_ width: CGFloat) {
        let regular = WritingPaneLayout(
            width: width,
            preferred: WritingPaneLayout.defaultWidth,
            directory: true,
            inspector: true,
            split: true,
            focused: false
        )
        #expect(regular.sidebar == 0)
        #expect(regular.inspector == 0)
        #expect(regular.editor == 0)
        #expect(regular.sidebar.isFinite && regular.inspector.isFinite && regular.editor.isFinite)
        #expect(regular.temporaryDirectory)
        #expect(regular.temporaryInspector)
        #expect(!regular.canSplit)

        let focused = WritingPaneLayout(
            width: width,
            preferred: WritingPaneLayout.defaultWidth,
            directory: true,
            inspector: true,
            split: true,
            focused: true
        )
        #expect(focused.sidebar == 0)
        #expect(focused.inspector == 0)
        #expect(focused.editor == 0)
        #expect(!focused.temporaryDirectory)
        #expect(!focused.temporaryInspector)
        #expect(!focused.canSplit)
    }

    @Test func transitionsReserveTextBeforeInspectorAndDirectory() {
        typealias Plan = WritingPaneLayout
        let preferred: CGFloat = 260
        func layout(_ width: CGFloat, split: Bool = true) -> Plan {
            Plan(width: width, preferred: preferred, directory: true, inspector: true, split: split, focused: false)
        }
        let minimum = Plan.minimumSplit + Plan.inspectorWidth
        let both = minimum + Plan.minimumWidth
        let initial = layout(minimum + preferred)
        #expect(initial.sidebar == preferred && initial.editor == Plan.minimumSplit)
        #expect(layout(both).sidebar == Plan.minimumWidth)
        #expect(layout(both - 1).temporaryDirectory)
        #expect(layout(minimum).inspector == Plan.inspectorWidth)
        #expect(layout(minimum - 1).temporaryInspector)
        #expect(layout(minimum - 1).sidebar > 0)
        #expect(!layout(Plan.minimumSplit - 1).canSplit)
        #expect(layout(Plan.minimumSplit).canSplit)
        #expect(layout(Plan.minimumEditor + Plan.inspectorWidth, split: false).editor == Plan.minimumEditor)
        #expect(layout(minimum + preferred) == initial)
    }

    @Test func invariantsHoldAcrossCombinationsAndExtremeWidth() {
        let widths: [CGFloat] = [0, 560, 623, 624, 750, 826, 889, 890, 1080, 1250, .greatestFiniteMagnitude]
        for width in widths {
            for directory in [false, true] {
                for inspector in [false, true] {
                    for split in [false, true] {
                        for focused in [false, true] {
                            let layout = WritingPaneLayout(
                                width: width,
                                preferred: 500,
                                directory: directory,
                                inspector: inspector,
                                split: split,
                                focused: focused
                            )
                            #expect(layout.sidebar.isFinite && layout.sidebar >= 0)
                            #expect(layout.inspector.isFinite && layout.inspector >= 0)
                            #expect(layout.editor.isFinite && layout.editor >= 0)
                            #expect(layout.sidebar + layout.inspector + layout.editor == width)
                            #expect(layout.canSplit == (layout.editor >= WritingPaneLayout.minimumSplit))
                            if focused {
                                #expect(layout.sidebar == 0 && layout.inspector == 0)
                                #expect(!layout.temporaryDirectory && !layout.temporaryInspector)
                            }
                            if !directory {
                                #expect(layout.sidebar == 0 && !layout.temporaryDirectory)
                            }
                            if !inspector {
                                #expect(layout.inspector == 0 && !layout.temporaryInspector)
                            }
                        }
                    }
                }
            }
        }

        let huge = WritingPaneLayout(
            width: .greatestFiniteMagnitude,
            preferred: 500,
            directory: true,
            inspector: true,
            split: true,
            focused: false
        )
        #expect(huge.sidebar == WritingPaneLayout.maximumWidth)
        #expect(huge.inspector == WritingPaneLayout.inspectorWidth)
        #expect(huge.editor.isFinite && huge.editor >= WritingPaneLayout.minimumSplit)
        #expect(!huge.temporaryDirectory && !huge.temporaryInspector)
        #expect(huge.canSplit)
    }
}
