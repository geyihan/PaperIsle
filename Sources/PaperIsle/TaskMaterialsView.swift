import SwiftUI
import IsleCore

extension Workspace {
    func materialEntry(_ key: EntryKey) -> Entry? {
        guard let shelf = shelves.first(where: { $0.id == key.library }) else { return nil }
        let index = indexes[key.library]
        let doc = index?.matches(shelf.library) == true
            ? index?.document(key.document, in: shelf.library)
            : shelf.library.documents.first(where: { $0.id == key.document })
        guard let doc else { return nil }
        return Entry(library: shelf.library, mode: shelf.mode, doc: doc)
    }

    func validateMaterialChoices(_ item: PlanItem, picked: [EntryKey: CustomerWorkbenchDocuments.Revision]) throws {
        for link in item.materials ?? [] {
            guard let expected = picked[link.key] else { continue }
            guard let shelf = shelves.first(where: { $0.id == link.key.library }),
                  expected == CustomerWorkbenchDocuments.Revision(shelf), materialEntry(link.key) != nil
            else { throw ExistingTaskLink.staleDocument }
        }
    }
}

struct TaskMaterialsView: View {
    @ObservedObject var model: Workspace
    @Binding var item: PlanItem
    @Binding var picked: [EntryKey: CustomerWorkbenchDocuments.Revision]
    let canReveal: Bool
    let canEdit: Bool
    @UIState private var picker: TaskDocumentSnapshot?
    @UIState private var preview: TaskMaterial?
    @UIState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Label("补充资料 · \(item.materials?.count ?? .zero)", systemImage: "doc.on.doc").font(.headline)
                Spacer()
                Button("添加资料…", systemImage: "plus") {
                    picker = TaskDocumentSnapshot(version: model.plans.generation, shelves: model.shelves,
                                                  state: model.local, indexes: model.indexes)
                }
                .disabled(!canEdit || model.inProgress || !item.canAddMaterials ||
                    (item.materials?.count ?? .zero) >= MaterialPolicy.perTask)
                .popover(item: $picker) { snapshot in
                    TaskDocumentPicker(snapshot: snapshot, close: { picker = nil }, attach: { _ in },
                        excluding: Set(item.documentKeys), capacity: MaterialPolicy.perTask - (item.materials?.count ?? .zero),
                        collect: { choices in
                            guard !model.inProgress, canEdit, snapshot.version == model.plans.generation else {
                                throw PlanArchivePolicy.stale
                            }
                            let entries = try choices.map { try snapshot.resolve($0, in: model.shelves) }
                            try item.appendMaterials(entries.map { TaskMaterial(key: $0.id, anchor: nil) })
                            for entry in entries {
                                if let shelf = model.shelves.first(where: { $0.id == entry.id.library }) {
                                    picked[entry.id] = .init(shelf)
                                }
                            }
                            picker = nil
                        })
                }
            }
            Text("补充资料随任务保存在本机，移除关联不会删除原文。").font(.caption).foregroundStyle(Ink.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            ForEach(item.materials ?? []) { link in
                let entry = model.materialEntry(link.key)
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: entry == nil ? "exclamationmark.triangle" : "doc.text").foregroundStyle(Ink.secondary)
                    VStack(alignment: .leading) {
                        Text(verbatim: entry?.doc.title ?? MaterialPolicy.unavailable)
                            .lineLimit(1).truncationMode(.middle)
                        Text(verbatim: link.anchor?.quote ?? entry?.libraryName ?? link.key.document.uuidString)
                            .lineLimit(1).font(.caption).foregroundStyle(Ink.secondary)
                    }
                    Spacer()
                    IconButton("eye", "预览资料") { preview = link }.disabled(entry == nil)
                    IconButton("arrow.up.forward.square", "打开原文") {
                        do {
                            guard canReveal, let entry, model.isTaskSourceCurrent(entry) else {
                                throw ExistingTaskLink.staleDocument
                            }
                            try model.revealPlan(PlanItem(title: entry.doc.title, key: link.key, anchor: link.anchor))
                        } catch { self.error = error.localizedDescription }
                    }.disabled(!canReveal || entry == nil)
                    IconButton("minus.circle", "解除此关联，保存任务后生效") {
                        let remaining = (item.materials ?? []).filter { $0.key != link.key }
                        item.materials = remaining.isEmpty ? nil : remaining
                        picked[link.key] = nil
                    }.disabled(!canEdit)
                }
            }
        }
        .popover(item: $preview) { link in
            if let entry = model.materialEntry(link.key) {
                MaterialPreview(entry: entry, quote: link.anchor?.quote, canOpen: canReveal, model: model)
            } else {
                Text(MaterialPolicy.unavailable).padding()
            }
        }
    }
}

struct MaterialPreview: View {
    let entry: Entry
    let quote: String?
    let canOpen: Bool
    @ObservedObject var model: Workspace
    var flexible = false
    private enum Layout {
        static let width: CGFloat = 420
        static let height: CGFloat = 300
        static let titleLines = 2
        static let libraryLines = 1
    }
    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(verbatim: entry.doc.title).font(.headline)
                .lineLimit(flexible ? Layout.titleLines : nil)
            Text(verbatim: entry.libraryName).font(.caption).foregroundStyle(Ink.secondary)
                .lineLimit(flexible ? Layout.libraryLines : nil)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                    if let quote { Text(verbatim: quote).foregroundStyle(Ink.accent) }
                    Text(verbatim: entry.doc.body)
                    ForEach(entry.doc.sources) { source in
                        DisclosureGroup {
                            LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                                ForEach(source.segments.indices, id: \.self) { index in
                                    let segment = source.segments[index]
                                    Text(verbatim: segment.locator).font(.caption).foregroundStyle(Ink.secondary)
                                    Text(verbatim: segment.text)
                                }
                            }
                        } label: { Label(source.name, systemImage: "paperclip") }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            if canOpen && model.activeEditor != nil && model.activeEditor?.key != entry.id {
                Button("在写作区作为参考打开") {
                    guard model.isTaskSourceCurrent(entry) else { return }
                    model.panel = nil
                    model.openReference(entry)
                }
            }
        }
        .padding()
        .frame(width: flexible ? nil : Layout.width, height: flexible ? nil : Layout.height)
    }
}
