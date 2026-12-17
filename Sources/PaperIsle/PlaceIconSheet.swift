import SwiftUI
import IsleCore

enum PlaceIconUI {
    static let panelID = "placeIcon", title = "图标与颜色", menu = title + "…"
    static let menuSymbol = "paintpalette"
    static let sharedNote = "这里编辑共享外观。本机另有自定义样式，可在「图标与颜色」中恢复默认。"
    static let unavailable = "原位置已移除，请关闭后重新选择。"
    static let invalid = "请输入六位十六进制颜色，例如 #007AFF。"
    static let palette = "标准色", custom = "自定义颜色", hex = "色值", placeholder = "#RRGGBB"
    static let resetSymbol = "默认图标", resetColor = "默认颜色", reset = "恢复默认"
    static let local = "仅此 Mac", icons = "图标", save = "保存", cancel = "取消"
    static let help = "打开系统调色盘", note = "只改变这台 Mac 上的显示，其他设备和共享成员不受影响。"
    static let check = "checkmark"
    static let width: CGFloat = 536, edge: CGFloat = 22, gap: CGFloat = 16, small: CGFloat = 8
    static let preview: CGFloat = 48, radius: CGFloat = 12, previewGlyph: CGFloat = 25
    static let symbol: CGFloat = 17, tick: CGFloat = 12, cell: CGFloat = 36, space: CGFloat = 5
    static let columns = 12, swatch: CGFloat = 26, ring: CGFloat = 32, border: CGFloat = 2
    static let hexWidth: CGFloat = 98, previewOpacity = 0.12, strokeOpacity = 0.14
    static let maxInputBytes = 32
}

struct PlaceIconButton: View {
    @ObservedObject var model: Workspace
    let target: PlaceIconTarget
    var body: some View {
        Button { model.panel = .placeIcon(target) } label: {
            Label(PlaceIconUI.menu, systemImage: PlaceIconUI.menuSymbol)
        }.disabled(model.inProgress)
    }
}

struct PlaceIconDraft {
    var symbol: String?
    private(set) var input: String
    var rgb: PlaceRGB? { PlaceRGB(input) }
    var invalid: Bool { !input.isEmpty && rgb == nil }
    var style: PlaceIconStyle? {
        guard !invalid else { return nil }
        let value = PlaceIconStyle(symbol: symbol, hex: rgb?.hex)
        return value.isValid ? value : nil
    }

    init(_ initial: PlaceIconStyle = PlaceIconStyle()) {
        symbol = initial.symbol
        input = initial.hex ?? ""
    }

    mutating func enter(_ value: String) {
        guard value.utf8.count <= PlaceIconUI.maxInputBytes else {
            input = String(decoding: value.utf8.prefix(PlaceIconUI.maxInputBytes), as: UTF8.self)
            return
        }
        input = value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct PlaceIconSubject {
    let title: String
    let symbol: String
    let tint: Color

    @MainActor init?(model: Workspace, target: PlaceIconTarget) {
        switch target {
        case .sidebar(let icon):
            (title, symbol) = icon.item
            tint = Ink.secondary
        case .place(.smart(let id)):
            guard let rule = model.local.rules?.first(where: { $0.id == id }) else { return nil }
            title = rule.name
            symbol = PlaceIconCatalog.smart
            tint = Ink.secondary
        case .place(let scope):
            guard let id = scope.libraryID, let shelf = model.shelves.first(where: { $0.id == id }) else { return nil }
            if let folderID = scope.folderID {
                guard let folder = model.indexes[id]?.byID[folderID] else { return nil }
                title = folder.name
                symbol = (folder.profile?.icon ?? .folder).rawValue
                tint = folder.profile?.color.ink ?? Ink.accent
            } else {
                title = shelf.displayName
                symbol = shelf.mode.placeSymbol
                tint = Ink.accent
            }
        }
    }
}

struct PlaceIconSheet: View {
    private typealias UI = PlaceIconUI
    @ObservedObject var model: Workspace
    let target: PlaceIconTarget
    @UIState private var draft: PlaceIconDraft
    @UIState private var issue: String?
    @Environment(\.dismiss) private var dismiss

    init(model: Workspace, target: PlaceIconTarget) {
        self.model = model
        self.target = target
        _draft = UIState(initialValue: PlaceIconDraft(model.local.placeIcon(in: target)))
    }

    var body: some View {
        let subject = PlaceIconSubject(model: model, target: target)
        VStack(alignment: .leading, spacing: UI.gap) {
            if let subject {
                let icon = PlaceIconDisplay(PlaceIconStyle(symbol: draft.symbol, hex: draft.rgb?.hex),
                                            defaultSymbol: subject.symbol, defaultTint: subject.tint)
                header(subject, icon)
                Divider()
                palette(icon)
                Divider()
                symbols(icon)
            } else {
                Text(UI.unavailable).foregroundStyle(.secondary)
            }
            Divider()
            if let issue { Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button(UI.reset) { draft = PlaceIconDraft(); issue = nil }
                Spacer()
                Button(UI.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(UI.save, action: save).keyboardShortcut(.defaultAction)
                    .disabled(subject == nil || draft.style == nil)
            }
        }
        .padding(UI.edge).frame(width: UI.width)
        .disabled(model.inProgress)
    }

    private func header(_ subject: PlaceIconSubject, _ icon: PlaceIconDisplay) -> some View {
        HStack(spacing: UI.radius) {
            Image(systemName: icon.symbol)
                .font(.system(size: UI.previewGlyph, weight: .medium)).foregroundStyle(icon.tint)
                .frame(width: UI.preview, height: UI.preview)
                .background(icon.fill.opacity(UI.previewOpacity), in: RoundedRectangle(cornerRadius: UI.radius))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: UI.space) {
                Text(verbatim: subject.title).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(UI.title).foregroundStyle(.secondary)
            }
            Spacer(minLength: UI.small)
            Text(UI.local).font(.callout).foregroundStyle(.secondary).help(UI.note)
        }
    }

    private func palette(_ icon: PlaceIconDisplay) -> some View {
        VStack(alignment: .leading, spacing: UI.small) {
            HStack {
                Text(UI.palette).font(.headline)
                Spacer()
                Button(UI.resetColor) { draft.enter("") }.buttonStyle(.link).disabled(draft.input.isEmpty)
            }
            HStack(spacing: .zero) {
                ForEach(PlaceIconCatalog.colors, id: \.hex) { item in
                    if let rgb = PlaceRGB(item.hex) {
                        let selected = draft.rgb == rgb
                        Button { draft.enter(item.hex) } label: {
                            ZStack {
                                Circle().fill(rgb.color).frame(width: UI.swatch, height: UI.swatch)
                                if selected {
                                    Circle().strokeBorder(rgb.color, lineWidth: UI.border).frame(width: UI.ring, height: UI.ring)
                                    Image(systemName: UI.check).font(.system(size: UI.tick, weight: .bold))
                                        .foregroundStyle(rgb.mark)
                                }
                            }
                            .frame(maxWidth: .infinity).frame(height: UI.cell).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(item.name + " " + item.hex)
                        .accessibilityLabel(item.name).accessibilityValue(item.hex)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            HStack(spacing: UI.small) {
                ColorPicker(UI.custom, selection: Binding(get: { icon.fill }, set: { color in
                    if let rgb = PlaceRGB(color: color) { draft.enter(rgb.hex) }
                }), supportsOpacity: false)
                .fixedSize().help(UI.help)
                Spacer()
                Text(UI.hex).foregroundStyle(.secondary)
                TextField(UI.placeholder, text: Binding(get: { draft.input }, set: { draft.enter($0) }))
                    .accessibilityLabel(UI.hex).font(.body.monospaced()).frame(width: UI.hexWidth)
            }
            if draft.invalid { Text(UI.invalid).font(.callout).foregroundStyle(.red) }
        }
    }

    private func symbols(_ icon: PlaceIconDisplay) -> some View {
        VStack(alignment: .leading, spacing: UI.small) {
            HStack {
                Text(UI.icons).font(.headline)
                Spacer()
                Button(UI.resetSymbol) { draft.symbol = nil }.buttonStyle(.link).disabled(draft.symbol == nil)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: UI.space), count: UI.columns), spacing: UI.space) {
                ForEach(PlaceIconCatalog.available, id: \.name) { item in
                    let selected = draft.symbol == item.name
                    Button { draft.symbol = item.name } label: {
                        Image(systemName: item.name).font(.system(size: UI.symbol))
                            .foregroundStyle(selected ? icon.tint : Ink.secondary)
                            .frame(maxWidth: .infinity).frame(height: UI.cell)
                            .background(selected ? icon.fill.opacity(UI.previewOpacity) : Ink.wash.opacity(UI.strokeOpacity),
                                        in: RoundedRectangle(cornerRadius: UI.small))
                            .overlay { if selected { RoundedRectangle(cornerRadius: UI.small).strokeBorder(icon.tint, lineWidth: UI.border) } }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help(item.label).accessibilityLabel(item.label)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func save() {
        guard let value = draft.style else { return }
        do {
            try model.setPlaceIcon(value, in: target)
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
