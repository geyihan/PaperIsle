import SwiftUI
import IsleCore

/// A copy of a library may keep the original document IDs. Resolve only against this library's snapshot.
struct DocumentRelationIndex: Sendable {
    struct Row: Identifiable, Sendable {
        let id: String
        let title: String
        let detail: String
        let key: EntryKey?
        var repairLabel: String?
    }

    let revision: ReadingRevision
    let attributes: [AttributeDraft]
    let outgoing: [Row]
    let incoming: [Row]

    static func mounted(_ original: Entry, in shelves: [Shelf]) -> Entry? {
        guard let live = shelves.first(where: { $0.id == original.id.library }),
              live.library.root == original.library.root, live.mode == original.mode,
              let doc = live.library.documents.first(where: { $0.id == original.id.document })
        else { return nil }
        return Entry(library: live.library, mode: live.mode, doc: doc)
    }

    init(_ entry: Entry, index: LibraryIndex? = nil) {
        let library = entry.library
        let current = entry.doc
        revision = ReadingRevision(entry)
        attributes = AttributeDraft.rows(current.attributes)
        let others = library.documents.filter { $0.id != current.id }
        let byID = Dictionary(others.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let tree = index ?? LibraryIndex(library)
        func location(_ doc: Document) -> String {
            let path = tree.compactPath(to: doc.folderID)
            return path.isEmpty ? entry.libraryName : path
        }
        func titleOrder(_ left: String, _ right: String) -> Bool {
            let result = left.localizedStandardCompare(right)
            return result == .orderedSame ? left < right : result == .orderedAscending
        }
        let labels = current.body.contains(DocumentAddition.opening)
            ? ReadingPage(entry: entry, sourceID: nil).referenceLabels : []
        outgoing = labels.sorted(by: titleOrder).map { label in
            guard let id = current.references[label] else {
                return Row(id: label, title: label, detail: "尚未绑定，可指定本库文档作为目标。", key: nil,
                           repairLabel: label)
            }
            guard let target = byID[id] else {
                return Row(id: label, title: label, detail: "目标已移除，或未包含在当前知识库中。", key: nil,
                           repairLabel: label)
            }
            let alias = label == target.title ? "" : "　·　正文显示为 [[\(label)]]"
            return Row(id: label, title: target.title, detail: location(target) + alias,
                       key: EntryKey(library: library.id, document: id), repairLabel: label)
        }
        incoming = others.filter { $0.references.values.contains(current.id) }.sorted {
            $0.title == $1.title ? $0.id.uuidString < $1.id.uuidString : titleOrder($0.title, $1.title)
        }.map { source in
            Row(id: source.id.uuidString, title: source.title, detail: location(source),
                key: EntryKey(library: library.id, document: source.id))
        }
    }
}

private enum RelationsLayout {
    static let height: CGFloat = 452
    static let inset: CGFloat = 22
    static let gap: CGFloat = 14
    static let rowGap: CGFloat = 6
    static let fieldWidth: CGFloat = 120
    static let labelLines = 2
    static let connect = "让其他文档引用本文…"
    static let bind = "绑定目标…"
    static let rebind = "更改目标…"
    static let stale = "知识库、文档或权限已变化，请重新打开双向链接。"
}

struct DocumentRelations: View {
    let entry: Entry
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var index: DocumentRelationIndex?
    @UIState private var request: LinkRequest?
    @UIState private var saved = false

    var body: some View {
        let live = DocumentRelationIndex.mounted(entry, in: model.shelves)
        let revision = live.map(ReadingRevision.init)
        return VStack(alignment: .leading, spacing: RelationsLayout.gap) {
            HStack {
                VStack(alignment: .leading, spacing: RelationsLayout.rowGap) {
                    Text(live?.doc.title ?? entry.doc.title).font(.title2.weight(.semibold)).lineLimit(1)
                    Text(entry.libraryName + (saved ? "　·　链接已更新" : ""))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let live, live.mode.writable {
                    Button(RelationsLayout.connect) {
                        request = LinkRequest(entry: live, mode: .connect)
                    }.disabled(model.inProgress || index?.revision != revision)
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            Group {
                if let live {
                    if let index, index.revision == revision {
                        contents(index, entry: live).disabled(model.inProgress)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    Text(RelationsLayout.stale).foregroundStyle(Ink.secondary)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(RelationsLayout.inset).frame(width: Desktop.sheetWidth, height: RelationsLayout.height)
        .task(id: revision) {
            guard let live else { index = nil; return }
            let tree = model.indexes[live.library.id]
            let work = Task.detached(priority: .userInitiated) { DocumentRelationIndex(live, index: tree) }
            let next = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled else { return }
            index = next
        }
        .sheet(item: $request) { action in
            LinkRepairSheet(model: model, request: action) { saved = true }
        }
    }

    private func contents(_ index: DocumentRelationIndex, entry: Entry) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: RelationsLayout.gap) {
                Text("文档属性").font(.headline)
                if index.attributes.isEmpty {
                    Text("暂无属性").foregroundStyle(.secondary)
                } else {
                    ForEach(index.attributes) { field in
                        HStack(alignment: .top, spacing: RelationsLayout.gap) {
                            Text(field.name).foregroundStyle(.secondary)
                                .frame(width: RelationsLayout.fieldWidth, alignment: .leading)
                            Text(field.value).fixedSize(horizontal: false, vertical: true)
                        }.textSelection(.enabled)
                    }
                }
                Divider()
                section("本文引用", rows: index.outgoing, entry: entry,
                        empty: "在正文中写入 [[标题]]，保存后可关联本库文档。")
                Divider()
                section("引用本文", rows: index.incoming, entry: entry, empty: "本库还没有其他文档引用本文。")
            }.padding(.trailing, RelationsLayout.rowGap)
        }
    }

    @ViewBuilder private func section(_ title: String, rows: [DocumentRelationIndex.Row], entry: Entry, empty: String) -> some View {
        Text("\(title)　\(rows.count)").font(.headline)
        if rows.isEmpty {
            Text(empty).foregroundStyle(.secondary)
        } else {
            ForEach(rows) { row in
                HStack(spacing: RelationsLayout.gap) {
                    if let key = row.key {
                        Button {
                            model.panel = nil
                            model.navigate(key)
                        } label: { line(row) }.buttonStyle(.plain)
                    } else {
                        line(row)
                    }
                    if let label = row.repairLabel, entry.mode.writable {
                        let action = row.key == nil ? RelationsLayout.bind : RelationsLayout.rebind
                        Button(action) {
                            request = LinkRequest(entry: entry, mode: .repair(label: label))
                        }
                        .controlSize(.small).fixedSize()
                        .accessibilityLabel(action + label)
                        .help("更改本文中所有 [[\(label)]] 的目标")
                    }
                }
            }
        }
    }

    private func line(_ row: DocumentRelationIndex.Row) -> some View {
        HStack {
            Image(systemName: row.key == nil ? "exclamationmark.circle" : "doc.text")
                .foregroundStyle(Ink.secondary)
            VStack(alignment: .leading, spacing: RelationsLayout.rowGap) {
                Text(row.title).lineLimit(RelationsLayout.labelLines)
                    .foregroundStyle(row.key == nil ? Ink.secondary : Ink.accent)
                Text(row.detail).font(.callout).foregroundStyle(.secondary).lineLimit(RelationsLayout.labelLines)
            }
            Spacer()
            if row.key != nil { Image(systemName: "chevron.right").foregroundStyle(Ink.secondary) }
        }.contentShape(Rectangle()).help(row.detail)
    }
}
