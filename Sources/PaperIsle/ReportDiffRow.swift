import SwiftUI

struct ReportDiffRow: View {
    private enum UI {
        static let maxInlineLength = 200
        static let prefixWidth: CGFloat = 14
        static let spacing: CGFloat = 6
        static let insets = EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8)
        static let cornerRadius: CGFloat = 4
        static let rowOpacity = (light: 0.12, dark: 0.22)
        static let inlineOpacity = (light: 0.28, dark: 0.42)
        static let added = (prefix: "+", label: "新增")
        static let removed = (prefix: "-", label: "删除")
        static let same = (prefix: " ", label: "未变更")
    }

    @Environment(\.colorScheme) private var colorScheme
    let line: HistoryComparison.Line
    let counterpart: String?
    init(line: HistoryComparison.Line, counterpart: String? = nil) { self.line = line; self.counterpart = counterpart }

    var body: some View {
        let style = rowStyle
        HStack(alignment: .firstTextBaseline, spacing: UI.spacing) {
            Text(verbatim: style.prefix).foregroundStyle(style.marker).frame(width: UI.prefixWidth, alignment: .leading)
            contentText(tint: style.tint).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(.body, design: .monospaced))
        .padding(UI.insets)
        .background(style.tint.opacity(colorScheme == .dark ? UI.rowOpacity.dark : UI.rowOpacity.light), in: RoundedRectangle(cornerRadius: UI.cornerRadius))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.content.isEmpty ? style.label : "\(style.label)：\(line.content)")
    }

    private var rowStyle: (prefix: String, label: String, tint: Color, marker: Color) {
        switch line.kind {
        case .added: return (UI.added.prefix, UI.added.label, .green, .green)
        case .removed: return (UI.removed.prefix, UI.removed.label, .red, .red)
        case .same: return (UI.same.prefix, UI.same.label, .clear, .secondary)
        }
    }

    private func contentText(tint: Color) -> Text {
        guard let range = changedRange() else { return Text(verbatim: line.content) }
        var text = AttributedString(line.content)
        if let low = AttributedString.Index(range.lowerBound, within: text),
           let high = AttributedString.Index(range.upperBound, within: text) {
            text[low..<high][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = tint.opacity(colorScheme == .dark ? UI.inlineOpacity.dark : UI.inlineOpacity.light)
        }
        return Text(text)
    }

    private func changedRange() -> Range<String.Index>? {
        if case .same = line.kind { return nil }
        let src = line.content
        guard let other = counterpart, !src.isEmpty, src != other,
              src.count <= UI.maxInlineLength, other.count <= UI.maxInlineLength else { return nil }
        var s0 = src.startIndex, o0 = other.startIndex
        while s0 < src.endIndex, o0 < other.endIndex, src[s0] == other[o0] { src.formIndex(after: &s0); other.formIndex(after: &o0) }
        var s1 = src.endIndex, o1 = other.endIndex
        while s1 > s0, o1 > o0, src[src.index(before: s1)] == other[other.index(before: o1)] { src.formIndex(before: &s1); other.formIndex(before: &o1) }
        return s0 < s1 ? s0..<s1 : nil
    }
}
