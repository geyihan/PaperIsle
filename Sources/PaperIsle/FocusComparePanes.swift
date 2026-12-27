import SwiftUI
import IsleCore
import OSLog

struct FocusComparePanes: View {
    private enum UI {
        static let paneWidth: CGFloat = 360
        static let paneHeight: CGFloat = 300
        static let line = 1
        static let visibleOpacity = 1.0
        static let readOnly = "只读对照 · 两侧可独立滚动"
        static let swap = "交换左右"
        static let swapHelp = "交换左右资料 ⌥⌘X"
        static let leftHelp = "查看左侧资料 ⌥⌘←"
        static let rightHelp = "查看右侧资料 ⌥⌘→"
        static let modifiers: EventModifiers = [.command, .option]
        static let swapKey = KeyboardShortcut("x", modifiers: modifiers)
        static let leftKey = KeyboardShortcut(.leftArrow, modifiers: modifiers)
        static let rightKey = KeyboardShortcut(.rightArrow, modifiers: modifiers)

        static func tabHelp(_ entry: Entry, trailing: Bool) -> String {
            "\(trailing ? rightHelp : leftHelp)\n\(entry.libraryName) · \(entry.doc.title)"
        }
    }

    static let minimumWidth = UI.paneWidth
    static let wideWidth = UI.paneWidth + MistLayout.interval + UI.paneWidth
    static let minimumHeight = UI.paneHeight + MistLayout.interval + ControlLayout.height

    let model: Workspace
    let pair: FocusComparePair
    @UIState private var swapped = false
    @UIState private var showingRight = false

    private var left: Entry { swapped ? pair.right : pair.left }
    private var right: Entry { swapped ? pair.left : pair.right }

    static func sideBySide(width: CGFloat) -> Bool {
        width.isFinite && width >= wideWidth
    }

    var body: some View {
        GeometryReader { geometry in
            if pair.left.id != pair.right.id {
                let wide = Self.sideBySide(width: geometry.size.width)
                let layout = wide ? AnyLayout(HStackLayout(spacing: MistLayout.interval)) : AnyLayout(ZStackLayout())
                VStack(spacing: MistLayout.interval) {
                    controls(wide: wide)
                    // A stable subtree per document keeps its scroll position and
                    // expanded attachments through swaps and width changes.
                    layout {
                        ForEach([left, right]) { entry in
                            let visible = wide || entry.id == (showingRight ? right.id : left.id)
                            preview(entry)
                                .opacity(visible ? UI.visibleOpacity : .zero)
                                .disabled(!visible)
                                .allowsHitTesting(visible)
                                .accessibilityHidden(!visible)
                        }
                    }
                }
            } else {
                Text(MaterialPolicy.invalid.localizedDescription).foregroundStyle(Ink.secondary)
            }
        }
        .frame(minWidth: Self.minimumWidth, minHeight: Self.minimumHeight)
    }

    private func controls(wide: Bool) -> some View {
        HStack(spacing: MistLayout.gap) {
            if wide {
                Label(UI.readOnly, systemImage: ReadOnlyTabPolicy.symbol)
                    .font(.callout).foregroundStyle(Ink.secondary)
                Spacer(minLength: .zero)
            } else {
                tab(left, trailing: false)
                tab(right, trailing: true)
            }
            Button {
                swapped.toggle()
                PlanArchivePolicy.log.info("Swapped focus comparison panes")
            } label: {
                Label(UI.swap, systemImage: ReferencePolicy.swapSymbol)
            }
            .fixedSize().keyboardShortcut(UI.swapKey).help(UI.swapHelp)
        }
        .frame(height: ControlLayout.height)
    }

    private func tab(_ entry: Entry, trailing: Bool) -> some View {
        let selected = showingRight == trailing
        let hint = UI.tabHelp(entry, trailing: trailing)
        return Button { showingRight = trailing } label: {
            Text(verbatim: entry.doc.title)
                .font(.callout.weight(selected ? .semibold : .regular))
                .lineLimit(UI.line).truncationMode(.middle)
                .foregroundStyle(selected ? Ink.accent : Ink.secondary)
                .padding(.horizontal, MistLayout.gap)
                .frame(minWidth: .zero, maxWidth: .infinity)
                .navigationTarget()
                .background(selected ? Ink.selected : Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        }
        .buttonStyle(NavigationPressStyle())
        .keyboardShortcut(trailing ? UI.rightKey : UI.leftKey)
        .accessibilityLabel(Text(verbatim: hint))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(hint)
    }

    private func preview(_ entry: Entry) -> some View {
        let quote = entry.id == pair.left.id ? pair.leftQuote : pair.rightQuote
        let shape = RoundedRectangle(cornerRadius: ControlLayout.radius)
        return MaterialPreview(entry: entry, quote: quote, canOpen: false, model: model, flexible: true)
            .frame(minWidth: .zero, maxWidth: .infinity, minHeight: .zero, maxHeight: .infinity)
            .foregroundStyle(Ink.primary)
            .background(Ink.sheet, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
    }
}
