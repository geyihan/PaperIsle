import Foundation

internal struct WritingPaneLayout: Equatable {
    static let defaultWidth: CGFloat = 230
    static let minimumWidth: CGFloat = 190
    static let maximumWidth: CGFloat = 340
    static let inspectorWidth: CGFloat = 266
    static let minimumEditor: CGFloat = 560
    static let minimumSplit: CGFloat = 624

    let sidebar: CGFloat
    let inspector: CGFloat
    let editor: CGFloat
    let temporaryDirectory: Bool
    let temporaryInspector: Bool
    let canSplit: Bool

    static func clamped(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultWidth }
        return min(maximumWidth, max(minimumWidth, value))
    }

    init(
        width: CGFloat,
        preferred: CGFloat,
        directory: Bool,
        inspector: Bool,
        split: Bool,
        focused: Bool
    ) {
        let availableWidth: CGFloat = width.isFinite && width > .zero ? width : .zero

        guard !focused else {
            self.sidebar = .zero
            self.inspector = .zero
            self.editor = availableWidth
            self.temporaryDirectory = false
            self.temporaryInspector = false
            self.canSplit = availableWidth >= Self.minimumSplit
            return
        }

        let reservedEditor = split && availableWidth >= Self.minimumSplit
            ? Self.minimumSplit
            : Self.minimumEditor
        var remaining = availableWidth - reservedEditor

        var inspectorWidth: CGFloat = .zero
        var temporaryInspector = false
        if inspector {
            if remaining >= Self.inspectorWidth {
                inspectorWidth = Self.inspectorWidth
                remaining -= Self.inspectorWidth
            } else {
                temporaryInspector = true
            }
        }

        var sidebarWidth: CGFloat = .zero
        var temporaryDirectory = false
        if directory {
            if remaining >= Self.minimumWidth {
                sidebarWidth = min(Self.clamped(preferred), remaining)
            } else {
                temporaryDirectory = true
            }
        }

        let editorWidth = availableWidth - sidebarWidth - inspectorWidth
        self.sidebar = sidebarWidth
        self.inspector = inspectorWidth
        self.editor = editorWidth
        self.temporaryDirectory = temporaryDirectory
        self.temporaryInspector = temporaryInspector
        self.canSplit = editorWidth >= Self.minimumSplit
    }
}
