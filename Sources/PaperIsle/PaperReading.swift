import SwiftUI

enum PaperReading {
    static let lineWidth: CGFloat = 720
    static let inset: CGFloat = 38
    static let narrowInset: CGFloat = 26
    static let top: CGFloat = 42
    static let contentsWidth: CGFloat = 202
    static let minimumMeasure: CGFloat = 584
    static let outerInset: CGFloat = 30
    static let requiredWidth = minimumMeasure + inset * 2 + contentsWidth + outerInset
    static let spread = lineWidth + inset * 2 + contentsWidth + outerInset
    static let outlineHeading = "本文目录"
    static let outlineTop = "回到开头"
    static let lineHeight: CGFloat = 5
    static let numberWidth: CGFloat = 23
    static let maxLevel = 3
    static let indent: CGFloat = 10
    static let contentsGap: CGFloat = 14
    static let contentsMargin: CGFloat = 12
    static let rowPadding: CGFloat = 9
    static let selectedRule: CGFloat = 2
    static let digitFormat = "%02d"
    static let bottomFraction: CGFloat = 0.999
    static let actionGap: CGFloat = 10
    static let actionTop: CGFloat = 19
    static let actionBottom: CGFloat = 21
    static let titleGap = actionTop + PaperLayout.actionHeight + actionBottom
    static let titleSize: CGFloat = 30
    static let compactTitle: CGFloat = 24
    static let headingDelta: CGFloat = 6
    static let compactHeadingDelta: CGFloat = 3
    static let headingSpace: CGFloat = 46
    static let sectionOffset: CGFloat = 22
    static let ruleThickness: CGFloat = 1
    static let outlineTextLines = 3
    static let lineFactor: CGFloat = 0.58
    static let compactLineFactor: CGFloat = 0.42
    static let paragraphSpace: CGFloat = 13
    static let titleTracking: CGFloat = 0.2
    static let edit = "编辑文档"
    static let share = "分享文档"
    static let plan = "加入计划"

    static func showsOutline(style: PaperStyle, width: CGFloat, enabled: Bool, count: Int) -> Bool {
        style == .plain && width.isFinite && width >= requiredWidth && enabled && count > .zero
    }
}

extension ReadingPage {
    /// Ordered UTF-16 anchors can be numerous in long PDFs. Avoid a full scan on every scroll.
    func sectionID(at offset: Int) -> Int? {
        guard !outline.isEmpty, (.zero...end).contains(offset) else { return nil }
        var low = outline.startIndex, high = outline.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if outline[mid].id <= offset { low = mid + 1 }
            else { high = mid }
        }
        return outline[max(outline.startIndex, low - 1)].id
    }
}

struct PaperOutline: View {
    private typealias Layout = PaperReading
    @ObservedObject var session: ReadingSession
    private struct Anchor: Hashable { let offset: Int }
    private var selected: Int? { session.activeSection ?? session.page.outline.first?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.contentsGap) {
            HStack {
                Text(Layout.outlineHeading).font(.headline)
                Spacer()
                IconButton("arrow.up.to.line", Layout.outlineTop) { session.go(to: .zero) }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    let entries = session.page.outline
                    LazyVStack(alignment: .leading, spacing: .zero) {
                        ForEach(entries.indices, id: \.self) { index in
                            row(entries[index], number: index + 1)
                        }
                    }
                }
                .onChange(of: selected, initial: true) { _, current in
                    if let current { proxy.scrollTo(Anchor(offset: current)) }
                }
            }
        }
        .padding(.top, Layout.top - MistLayout.verticalInset)
        .padding(.bottom, Layout.contentsMargin)
        .frame(width: Layout.contentsWidth)
        .padding(.trailing, Layout.outerInset)
    }

    private func row(_ section: ReadingPage.Section, number: Int) -> some View {
        let active = selected == section.id
        let baseDepth = session.page.outline.first?.depth ?? section.depth
        let level = min(Layout.maxLevel, max(.zero, section.depth - baseDepth))
        return Button {
            session.go(to: section.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: MistLayout.compact) {
                Text(verbatim: String(format: Layout.digitFormat, number))
                    .font(.caption.monospacedDigit()).frame(minWidth: Layout.numberWidth, alignment: .leading)
                Text(verbatim: section.label).lineLimit(Layout.outlineTextLines).multilineTextAlignment(.leading)
                    .lineSpacing(MistLayout.compact).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: MistLayout.toolbarFont, weight: active ? .medium : .regular))
            .foregroundStyle(active ? Ink.accent : Ink.secondary)
            .padding(.leading, Layout.contentsMargin + CGFloat(level) * Layout.indent)
            .padding(.trailing, MistLayout.gap)
            .padding(.vertical, Layout.rowPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                Rectangle().fill(active ? Ink.accent : Ink.edge)
                    .frame(width: active ? Layout.selectedRule : MistLayout.separator)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(section.label)
        .accessibilityAddTraits(active ? .isSelected : [])
        .id(Anchor(offset: section.id))
    }
}

/// Hosted inside the text view's title spacing. No controls are inserted in page.text.
struct PaperArticleActions: View {
    @ObservedObject var model: Workspace
    let entry: Entry

    var body: some View {
        HStack(spacing: PaperReading.actionGap) {
            if entry.mode.writable {
                Button(PaperReading.edit) { model.editCurrentArticle(entry) }.paperAction()
            } else {
                Button(PaperReading.share) { model.panel = .export(entry.library, selected: entry.doc.id) }
                    .paperAction()
            }
            Button(PaperReading.plan) { model.planDocument(entry) }.paperAction(primary: false)
        }
        .disabled(model.inProgress || model.panel != nil || model.current != entry.id)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.paperStyle, PaperStyle.plain)
    }
}
