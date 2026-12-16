import SwiftUI
import IsleCore

enum LibraryViewMode: String, Codable, CaseIterable {
    case list = "列表", table = "表格", cards = "卡片", graph = "图谱"

    var symbol: String {
        switch self {
        case .list: return "list.bullet"
        case .table: return "tablecells"
        case .cards: return "square.grid.2x2"
        case .graph: return "point.3.connected.trianglepath.dotted"
        }
    }
}

private enum ViewLayout {
    static let cardWidth: CGFloat = 232
    static let cardHeight: CGFloat = 168
    static let gap: CGFloat = 14
    static let corner: CGFloat = 8
    static let titleWidth: CGFloat = 166
    static let compactWidth: CGFloat = 60
    static let fieldWidth: CGFloat = 90
    static let projectWidth: CGFloat = 112
    static let missing = "—"
}

struct AlternateLibraryView: View {
    @ObservedObject var model: Workspace
    let mode: LibraryViewMode

    var body: some View {
        Group {
            if model.results.isEmpty {
                DirectoryEmpty(model: model)
            } else {
                switch mode {
                case .table: table
                case .cards: cards
                case .graph: LibraryGraph(model: model, data: LibraryGraphData(model.results))
                case .list:
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(model.results) { entry in
                                CatalogueRow(model: model, entry: entry) { toggle(entry) }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .id(model.scope)
    }

    private func toggle(_ entry: Entry) {
        guard model.checked.first?.library == nil || model.checked.first?.library == entry.id.library else {
            model.notify("批量整理限同一知识库")
            return
        }
        if !model.checked.insert(entry.id).inserted { model.checked.remove(entry.id) }
    }

    private var table: some View {
        Table(model.results) {
            TableColumn("文档名称") { entry in
                Button { model.choose(entry.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: entry.doc.sources.isEmpty ? "note.text" : "doc.text")
                            .foregroundStyle(Ink.secondary)
                        Text(entry.doc.title).lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(model.searchPath(for: entry) + FolderBrowsePolicy.pathSeparator + entry.doc.title)
                    .contextMenu { EntryActions(model: model, entry: entry) }
            }.width(min: ViewLayout.titleWidth, ideal: ViewLayout.cardWidth)
            TableColumn(DocumentField.type.rawValue) { entry in
                field(.type, entry)
            }.width(min: ViewLayout.compactWidth, ideal: ViewLayout.fieldWidth)
            TableColumn(DocumentField.project.rawValue) { entry in
                field(.project, entry)
            }.width(min: ViewLayout.fieldWidth, ideal: ViewLayout.projectWidth)
            TableColumn(DocumentField.status.rawValue) { entry in
                field(.status, entry)
            }.width(min: ViewLayout.compactWidth, ideal: ViewLayout.fieldWidth)
            TableColumn(DocumentField.author.rawValue) { entry in
                field(.author, entry)
            }.width(min: ViewLayout.compactWidth, ideal: ViewLayout.fieldWidth)
            TableColumn(DocumentField.version.rawValue) { entry in
                field(.version, entry)
            }.width(min: ViewLayout.compactWidth, ideal: ViewLayout.compactWidth)
            TableColumn("更新时间") { entry in
                Text(entry.doc.modified.formatted(Desktop.dateFormat)).monospacedDigit().foregroundStyle(Ink.secondary)
            }.width(min: BrowserLayout.dateWidth, ideal: BrowserLayout.dateWidth)
        }
    }

    private func field(_ key: DocumentField, _ entry: Entry) -> some View {
        let value = entry.doc.attributes[key.rawValue]
        return Text(value ?? ViewLayout.missing)
            .foregroundStyle(value == nil ? Ink.secondary : Ink.primary)
            .lineLimit(1).help(value ?? "未填写" + key.rawValue)
    }

    private var cards: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: ViewLayout.cardWidth), spacing: ViewLayout.gap)],
                      spacing: ViewLayout.gap) {
                ForEach(model.results) { entry in
                    Button { model.choose(entry.id) } label: {
                        DocumentCard(entry: entry, hit: model.searchHit(for: entry.id), path: model.searchPath(for: entry),
                                     saved: model.local.favorites.contains(entry.id))
                    }.buttonStyle(.plain)
                        .contextMenu { EntryActions(model: model, entry: entry) }
                }
            }.padding(BrowserLayout.inset)
        }
    }
}

private struct DocumentCard: View {
    let entry: Entry
    let hit: SearchHit?
    let path: String
    let saved: Bool
    @UIState private var hover = false

    private var footnote: String {
        if hit != nil { return path }
        if !entry.doc.tags.isEmpty { return entry.doc.tags.map { "#" + $0 }.joined(separator: "  ") }
        return entry.doc.attributes[DocumentField.project.rawValue] ?? entry.libraryName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: entry.doc.sources.isEmpty ? "note.text" : "doc.text")
                Text(entry.doc.attributes[DocumentField.type.rawValue] ?? entry.libraryName).lineLimit(1)
                Spacer(minLength: 0)
                if saved { Image(systemName: "bookmark.fill").foregroundStyle(Ink.accent) }
                Text(entry.doc.modified.formatted(Desktop.dateFormat)).monospacedDigit().fixedSize()
            }.font(.caption).foregroundStyle(Ink.secondary)
            Text(entry.doc.title).font(.headline).lineLimit(2)
            SearchPreview(hit: hit, library: nil, fallback: entry.excerpt(for: "")).font(.callout).foregroundStyle(Ink.secondary)
                .lineLimit(3).multilineTextAlignment(.leading).lineSpacing(3)
            Spacer(minLength: 0)
            Text(footnote).font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
        }
        .padding(ViewLayout.gap).frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: ViewLayout.cardHeight)
        .background(hover ? Ink.chrome : Ink.sheet, in: RoundedRectangle(cornerRadius: ViewLayout.corner))
        .overlay { RoundedRectangle(cornerRadius: ViewLayout.corner).stroke(hover ? Ink.secondary : Ink.edge) }
        .contentShape(Rectangle()).onHover { hover = $0 }
        .help(path + FolderBrowsePolicy.pathSeparator + entry.doc.title)
    }
}

/// Resolve immutable references only inside the displayed set. A shared copy
/// may contain the same document IDs as the original, but is a separate graph.
struct LibraryGraphData {
    enum Limits {
        static let nodes = 48
        static let edges = 144
    }

    struct Edge: Hashable {
        let source: EntryKey
        let target: EntryKey
    }

    struct Component: Identifiable {
        let id: EntryKey
        let nodes: [Entry]
        let edges: [Edge]
    }

    let total: Int
    let shown: Int
    let edges: [Edge]
    let truncatedEdges: Bool
    let components: [Component]
    let isolated: [Entry]

    init(_ entries: [Entry]) {
        total = entries.count
        var seen = Set<EntryKey>()
        let items = entries.prefix(Limits.nodes).filter { seen.insert($0.id).inserted }
        shown = items.count
        var links = [Edge]()
        var adjacency = [EntryKey: Set<EntryKey>]()
        var omitted = false
        for entry in items {
            let targets = Set(entry.doc.references.values)
            for other in items where other.library.id == entry.library.id && other.id != entry.id
                && targets.contains(other.doc.id) {
                guard links.count < Limits.edges else { omitted = true; break }
                links.append(Edge(source: entry.id, target: other.id))
                adjacency[entry.id, default: []].insert(other.id)
                adjacency[other.id, default: []].insert(entry.id)
            }
        }
        edges = links
        truncatedEdges = omitted
        isolated = items.filter { adjacency[$0.id] == nil }
        var groups = [Component]()
        var visited = Set<EntryKey>()
        for item in items where adjacency[item.id] != nil && !visited.contains(item.id) {
            var found = Set<EntryKey>()
            var stack = [item.id]
            while let id = stack.popLast() {
                guard visited.insert(id).inserted else { continue }
                found.insert(id)
                stack.append(contentsOf: adjacency[id] ?? [])
            }
            let nodes = items.filter { found.contains($0.id) }.sorted {
                (adjacency[$0.id]?.count ?? 0) > (adjacency[$1.id]?.count ?? 0)
            }
            groups.append(Component(id: item.id, nodes: nodes, edges: links.filter { found.contains($0.source) }))
        }
        components = groups
    }
}

private struct LibraryGraph: View {
    let model: Workspace
    let data: LibraryGraphData

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("\(data.shown) 篇文档　\(data.edges.count) 条关联")
                    Spacer()
                    Text("箭头指向被引用的文档")
                }
                if data.shown < data.total || data.truncatedEdges {
                    Text("结果较多，仅绘制前 \(data.shown) 篇中的前 \(data.edges.count) 条关联。可按标签或目录缩小范围。")
                        .foregroundStyle(Ink.accent)
                }
            }.foregroundStyle(Ink.secondary).font(.callout)
                .padding(.horizontal, BrowserLayout.inset).padding(.vertical, 10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: ViewLayout.gap) {
                    ForEach(data.components) { group in
                        Text(group.nodes.first?.libraryName ?? "").font(.subheadline.weight(.medium))
                            .foregroundStyle(Ink.secondary)
                        GraphCluster(model: model, group: group)
                        Divider()
                    }
                    if !data.isolated.isEmpty {
                        Text("当前图中没有连线 · \(data.isolated.count)").font(.headline)
                        if data.edges.isEmpty {
                            Text("在编辑器中插入文档链接，保存后即可在同一知识库内查看关联。")
                                .foregroundStyle(Ink.secondary)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: ViewLayout.titleWidth), alignment: .leading)],
                                  alignment: .leading, spacing: ViewLayout.gap) {
                            ForEach(data.isolated) { entry in
                                Button { model.choose(entry.id) } label: {
                                    Label(entry.doc.title, systemImage: "doc.text").lineLimit(1)
                                }.buttonStyle(.plain).help(model.searchPath(for: entry) + FolderBrowsePolicy.pathSeparator + entry.doc.title)
                                    .contextMenu { EntryActions(model: model, entry: entry) }
                            }
                        }
                    }
                }.padding(BrowserLayout.inset)
            }
        }
    }
}

/// Place the most connected document in the centre. Each successive ring
/// adds enough room for the same minimum spacing between clickable labels.
struct LibraryGraphLayout {
    static let node = CGSize(width: 136, height: 46)
    private static let radius = CGSize(width: 216, height: 112)
    private static let perRing = 8
    private static let triangleCount = 3
    private static let margin: CGFloat = 8

    let size: CGSize
    let centers: [EntryKey: CGPoint]

    init(_ keys: [EntryKey]) {
        guard let first = keys.first else {
            size = .zero
            centers = [:]
            return
        }
        var points = [first: CGPoint.zero]
        var ring = 1
        var remaining = keys.dropFirst()
        while !remaining.isEmpty {
            let segment = remaining.prefix(Self.perRing * ring)
            for (position, key) in segment.enumerated() {
                let angle = 2 * CGFloat.pi * CGFloat(position) / CGFloat(segment.count)
                points[key] = CGPoint(x: cos(angle) * Self.radius.width * CGFloat(ring),
                                      y: sin(angle) * Self.radius.height * CGFloat(ring))
            }
            ring += 1
            remaining = remaining.dropFirst(segment.count)
        }
        // The other two titles would otherwise obscure their mutual edge behind the centre.
        if keys.count == Self.triangleCount {
            points[first] = CGPoint(x: 0, y: -Self.radius.height)
        }
        let x = points.values.map(\.x), y = points.values.map(\.y)
        let left = (x.min() ?? 0) - Self.node.width / 2 - Self.margin
        let top = (y.min() ?? 0) - Self.node.height / 2 - Self.margin
        size = CGSize(width: (x.max() ?? 0) + Self.node.width / 2 + Self.margin - left,
                      height: (y.max() ?? 0) + Self.node.height / 2 + Self.margin - top)
        centers = points.mapValues { CGPoint(x: $0.x - left, y: $0.y - top) }
    }
}

private struct GraphCluster: View {
    private enum Drawing {
        static let arrow: CGFloat = 8
        static let gap: CGFloat = 4
        static let spread = CGFloat.pi / 6
        static let highlighted: CGFloat = 1.8
        static let normal: CGFloat = 1
        static let titleScale: CGFloat = 0.82
    }

    let model: Workspace
    let group: LibraryGraphData.Component
    @UIState private var hover: EntryKey?

    var body: some View {
        let layout = LibraryGraphLayout(group.nodes.map(\.id))
        GeometryReader { frame in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    ZStack {
                        connections(layout)
                        ForEach(group.nodes) { entry in
                            if let point = layout.centers[entry.id] {
                                node(entry).id(entry.id).position(point)
                            }
                        }
                    }.frame(width: layout.size.width, height: layout.size.height)
                        .frame(minWidth: frame.size.width)
                }
                .onAppear {
                    if layout.size.width > frame.size.width, let first = group.nodes.first {
                        proxy.scrollTo(first.id, anchor: .center)
                    }
                }
            }
        }.frame(height: layout.size.height)
    }

    private func connections(_ layout: LibraryGraphLayout) -> some View {
        Canvas { context, _ in
            for link in group.edges {
                guard let from = layout.centers[link.source], let to = layout.centers[link.target] else { continue }
                let dx = to.x - from.x, dy = to.y - from.y
                guard dx != 0 || dy != 0 else { continue }
                let insetX = LibraryGraphLayout.node.width / 2 + Drawing.gap
                let insetY = LibraryGraphLayout.node.height / 2 + Drawing.gap
                let ratio = 1 / max(abs(dx) / insetX, abs(dy) / insetY)
                let start = CGPoint(x: from.x + dx * ratio, y: from.y + dy * ratio)
                let end = CGPoint(x: to.x - dx * ratio, y: to.y - dy * ratio)
                let angle = atan2(dy, dx)
                var stroke = Path()
                stroke.move(to: start)
                stroke.addLine(to: end)
                for direction in [angle - Drawing.spread, angle + Drawing.spread] {
                    stroke.move(to: end)
                    stroke.addLine(to: CGPoint(x: end.x - Drawing.arrow * cos(direction),
                                               y: end.y - Drawing.arrow * sin(direction)))
                }
                let highlighted = hover == link.source || hover == link.target
                let color = highlighted ? Ink.accent : (hover == nil ? Ink.secondary : Ink.wash)
                context.stroke(stroke, with: .color(color), lineWidth: highlighted ? Drawing.highlighted : Drawing.normal)
            }
        }.allowsHitTesting(false)
    }

    private func node(_ entry: Entry) -> some View {
        let incoming = group.edges.filter { $0.target == entry.id }.count
        let outgoing = group.edges.filter { $0.source == entry.id }.count
        let active = entry.id == hover
        let shape = RoundedRectangle(cornerRadius: ViewLayout.corner, style: .continuous)
        return Button { model.choose(entry.id) } label: {
            VStack(spacing: 3) {
                Text(entry.doc.title).lineLimit(1).truncationMode(.middle).font(.callout.weight(.medium))
                    .minimumScaleFactor(Drawing.titleScale)
                Text("\(incoming) 处引用它 · 引用 \(outgoing) 篇").font(.caption2).foregroundStyle(Ink.secondary)
            }.padding(.horizontal, Drawing.gap)
                .frame(width: LibraryGraphLayout.node.width, height: LibraryGraphLayout.node.height)
                .background(active ? Ink.selected : Ink.chrome, in: shape)
                .overlay { shape.stroke(active ? Ink.accent : Ink.wash) }
                .contentShape(shape)
        }.buttonStyle(.plain).help(entry.libraryName + FolderBrowsePolicy.pathSeparator + entry.doc.title)
            .onHover { inside in
                if inside { hover = entry.id } else if active { hover = nil }
            }.contextMenu { EntryActions(model: model, entry: entry) }
    }
}
