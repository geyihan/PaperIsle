import SwiftUI
import IsleCore

enum CustomerMaterialUI {
    static let title = "客户资料目录"
    static let shared = "客户公共资料"
    static let unavailable = "目录不可用"
    static let note = "自动包含所选目录及其子目录。解除绑定保留文档和任务。"
    static let search = "搜索范围内的文档、任务和项目"
    static let add = "跨库关联"
    static let scoped = "返回范围内搜索"
    static let width: CGFloat = 412
    static let height: CGFloat = 428
    static let hitHeight: CGFloat = 72
    static let highlightOpacity = 0.18
}

extension CustomerDirectory {
    struct Choice: Identifiable {
        let id: CustomerDirectory
        let path: String
    }

    static func choices(_ shelves: [Shelf], indexes: [UUID: LibraryIndex]) -> [Choice] {
        shelves.flatMap { shelf -> [Choice] in
            guard !shelf.library.folders.isEmpty else { return [] }
            let index = indexes[shelf.id].flatMap { $0.matches(shelf.library) ? $0 : nil } ?? LibraryIndex(shelf.library)
            return shelf.library.folders.map { folder in
                let parts = [shelf.displayName] + index.path(to: folder.id).map(\.name)
                return Choice(id: .init(library: shelf.id, folder: folder.id), path: parts.joined(separator: QuickOpenPolicy.breadcrumb))
            }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
    }

    /// Expand once per library. Missing UUIDs never fall back to a matching
    /// path, and a nested selection cannot contribute a second copy.
    static func included(_ links: [Self], in shelf: Shelf) throws -> Set<UUID> {
        var pending = links.filter { $0.library == shelf.id }.map(\.folder)
        guard !pending.isEmpty else { return [] }
        let all = shelf.library.folders
        let ids = Set(all.map(\.id))
        guard ids.count == all.count else { throw MaterialPolicy.invalid }
        let children = Dictionary(grouping: all, by: \.parentID)
        var seen = Set<UUID>()
        while let next = pending.popLast() {
            try Task.checkCancellation()
            guard ids.contains(next), seen.insert(next).inserted else { continue }
            if let nested = children[next] { pending.append(contentsOf: nested.map(\.id)) }
        }
        return seen
    }
}

struct CustomerDirectoryPicker: View {
    private typealias UI = CustomerMaterialUI
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let customer: String
    let close: () -> Void
    @UIState private var version: UUID?
    @UIState private var revisions = [CustomerWorkbenchDocuments.Revision]()
    @UIState private var choices = [CustomerDirectory.Choice]()
    @UIState private var selected = [CustomerDirectory]()
    @UIState private var query = ""
    @UIState private var problem: String?

    var body: some View {
        let known = Set(choices.map(\.id))
        let valid = (try? PlanPolicy.checkInput(query, UI.title, limit: Policy.maxQuery)) != nil
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.title + PlanPolicy.separator + String(selected.count)).font(.headline)
            Text(UI.note).font(.caption).foregroundStyle(Ink.secondary)
            TextField("搜索知识库或目录", text: $query)
            if !valid { Text("请输入有效的单行搜索词。").foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                    ForEach(selected.filter { !known.contains($0) }, id: \.self) { key in
                        HStack {
                            Text(UI.unavailable + PlanPolicy.separator + key.folder.uuidString).lineLimit(1).truncationMode(.middle)
                            Button("解除") { selected.removeAll { $0 == key } }
                        }
                    }
                    if choices.isEmpty { Text("没有可用的知识库目录").foregroundStyle(Ink.secondary) }
                    if valid {
                        ForEach(choices.filter { query.clean.isEmpty || $0.path.localizedCaseInsensitiveContains(query.clean) }) { row in
                            Toggle(isOn: Binding(get: { selected.contains(row.id) }, set: { on in
                                if !on { selected.removeAll { $0 == row.id } }
                                else if selected.count >= MaterialPolicy.perCustomer { problem = MaterialPolicy.limit.localizedDescription }
                                else if !selected.contains(row.id) { selected.append(row.id) }
                            })) {
                                Text(verbatim: row.path).lineLimit(2).truncationMode(.middle)
                            }.help(row.path)
                        }
                    }
                }.padding(.vertical, MistLayout.gap)
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        guard let version, model.omniEnabled, model.canSwitchEditor,
                              revisions == model.shelves.map(CustomerWorkbenchDocuments.Revision.init) else {
                            throw ExistingTaskLink.staleDocument
                        }
                        try store.setCustomerDirectories(selected, customer: customer, version: version)
                        close()
                    } catch { problem = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(width: UI.width, height: UI.height)
        .onAppear {
            guard version == nil else { return }
            version = store.generation
            revisions = model.shelves.map(CustomerWorkbenchDocuments.Revision.init)
            choices = CustomerDirectory.choices(model.shelves, indexes: model.indexes)
            selected = store.directories[customer] ?? []
        }
    }
}

struct CustomerSearchResult: Identifiable, Sendable {
    enum Target: Hashable, Sendable { case project(String), task(UUID) }
    let id: Target
    let title: String
    let field: String
    let excerpt: MaterialExcerpt

    static func task(_ item: PlanItem, term: String) -> Self? {
        if let hit = MaterialExcerpt.find(term, in: item.title) {
            return Self(id: .task(item.id), title: item.title, field: item.origin.label + PlanPolicy.separator + "任务", excerpt: hit)
        }
        guard let note = MaterialExcerpt.find(term, in: item.note) else { return nil }
        return Self(id: .task(item.id), title: item.title, field: "计划备注", excerpt: note)
    }
}

struct CustomerHighlight: View {
    let field: String
    let excerpt: MaterialExcerpt

    var body: some View {
        var text = AttributedString(excerpt.text)
        if let range = Range(excerpt.hit, in: text) {
            text[range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Ink.accent.opacity(CustomerMaterialUI.highlightOpacity)
            text[range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Ink.primary
        }
        return (Text(verbatim: field + PlanPolicy.separator) + Text(text))
            .font(.callout).lineLimit(1).foregroundStyle(Ink.secondary)
    }
}
