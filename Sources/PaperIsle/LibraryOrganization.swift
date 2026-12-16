import SwiftUI
import IsleCore

private enum OrganizationLayout {
    static let title = "保存位置"
    static let root = "根目录"
    static let missing = "文件夹不可用"
    static let separator = " / "
    static let searchSeparator: Character = "/"
    static let maxSearchBytes = Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size
    static let sheetWidth: CGFloat = 476
    static let pickerWidth: CGFloat = 336
    static let pickerHeight: CGFloat = 246
    static let indent: CGFloat = 12
    static let visibleIndentLevels = 5
    static let visiblePathComponents = 4
    static let tagListHeight: CGFloat = 140
    static let edge: CGFloat = 22
    static let spacing: CGFloat = 14
    static let labelLines = 2
}

enum LibraryTags {
    static let separator = "，"
    private static let delimiters = CharacterSet(charactersIn: "," + separator)
    private static let marker: Character = "#"
    static let maxInputBytes = Policy.maxTags *
        (Policy.maxTagName * MemoryLayout<Unicode.Scalar>.size + " # ， ".utf8.count)

    static func parse(_ raw: String) throws -> [String] {
        guard raw.utf8.count <= maxInputBytes,
              raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("标签输入过长或包含换行、控制字符。")
        }
        guard !raw.clean.isEmpty else { return [] }
        var labels = [String]()
        for token in raw.components(separatedBy: delimiters) {
            var part = token.clean[...]
            if part.first == marker { part = part.dropFirst() }
            for field in part.split(separator: marker, omittingEmptySubsequences: false) {
                guard !field.isEmpty else { throw Problem("标签不能为空，请检查分隔符。") }
                labels.append(String(field))
            }
        }
        return try Organization.tags(labels)
    }

    static func options(_ documents: [Document]) -> [String] {
        var unique: [String: String] = [:]
        for doc in documents {
            for tag in doc.tags {
                let key = Organization.key(tag)
                if unique[key] == nil { unique[key] = tag }
            }
        }
        return unique.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// Rows share one immutable parent table. Building a picker never materializes every path.
private struct FolderPaths {
    let byID: [UUID: LibraryFolder]

    init(_ folders: [LibraryFolder]) {
        byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func path(_ id: UUID?, showing limit: Int? = nil) -> String {
        guard let id else { return OrganizationLayout.root }
        var path = [String]()
        var seen = Set<UUID>()
        var current: UUID? = id
        while let node = current {
            if let limit, path.count == limit {
                path.append("…")
                break
            }
            guard seen.insert(node).inserted, let folder = byID[node] else { return OrganizationLayout.missing }
            path.append(folder.name)
            current = folder.parentID
        }
        return path.reversed().joined(separator: OrganizationLayout.separator)
    }
}

extension Library {
    func folderPath(_ id: UUID?) -> String {
        guard let id else { return OrganizationLayout.root }
        return FolderPaths(folders).path(id)
    }

    func children(of id: UUID?) -> [LibraryFolder] {
        folders.filter { $0.parentID == id }.sorted(by: Self.before)
    }

    private static func before(_ a: LibraryFolder, _ b: LibraryFolder) -> Bool {
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
    }

    func descendantIDs(of id: UUID) -> Set<UUID> {
        guard folders.contains(where: { $0.id == id }) else { return [] }
        let groups = Dictionary(grouping: folders, by: \.parentID)
        var pending = [id]
        var seen = Set<UUID>()
        while let current = pending.popLast() {
            guard seen.insert(current).inserted else { continue }
            for child in groups[current] ?? [] { pending.append(child.id) }
        }
        return seen
    }

    func documentIDs(in id: UUID?) -> Set<UUID> {
        guard let id else { return Set(documents.map(\.id)) }
        let included = descendantIDs(of: id)
        return Set(documents.compactMap { doc in
            guard let folder = doc.folderID, included.contains(folder) else { return nil }
            return doc.id
        })
    }

    struct FolderOption: Identifiable {
        let id: UUID?
        let name: String
        let depth: Int
        fileprivate let paths: FolderPaths
        var path: String { paths.path(id) }
        var compactPath: String { paths.path(id, showing: OrganizationLayout.visiblePathComponents) }

        /// Input is the preorder list from folderOptions. A matching subtree is contiguous.
        static func matching(_ rows: [Self], query: String, includingDescendants: Bool = true) -> [Self] {
            guard query.utf8.count <= OrganizationLayout.maxSearchBytes, query.count <= Policy.maxQuery,
                  query.rangeOfCharacter(from: .controlCharacters) == nil else { return [] }
            guard !query.clean.isEmpty else { return rows }
            let parts = query.split(separator: OrganizationLayout.searchSeparator).map { String($0).clean }
            guard let last = parts.last, !parts.contains(where: \.isEmpty) else { return [] }
            let ancestors = parts.dropLast().reversed()
            var matchedDepth: Int?
            return rows.filter { row in
                if let depth = matchedDepth, row.depth > depth { return true }
                matchedDepth = nil
                guard row.name.localizedCaseInsensitiveContains(last) else { return false }
                var node = row.id
                for part in ancestors {
                    guard let child = node, let parent = row.paths.byID[child]?.parentID,
                          let folder = row.paths.byID[parent],
                          folder.name.localizedCaseInsensitiveContains(part) else { return false }
                    node = parent
                }
                if includingDescendants && row.id != nil { matchedDepth = row.depth }
                return true
            }
        }
    }

    func folderOptions(excluding ignored: UUID? = nil) -> [FolderOption] {
        let paths = FolderPaths(folders)
        let groups = Dictionary(grouping: folders, by: \.parentID).mapValues { $0.sorted(by: Self.before) }
        var seen = Set<UUID>()
        var result = [FolderOption(id: nil, name: OrganizationLayout.root, depth: 0, paths: paths)]
        var pending = (groups[nil] ?? []).reversed().map { ($0, 1) }
        while let (folder, depth) = pending.popLast() {
            guard folder.id != ignored, seen.insert(folder.id).inserted else { continue }
            result.append(.init(id: folder.id, name: folder.name, depth: depth, paths: paths))
            for child in (groups[folder.id] ?? []).reversed() {
                pending.append((child, depth + 1))
            }
        }
        return result
    }
}

struct FolderPicker: View {
    let library: Library
    @Binding var selection: UUID?
    let excluding: UUID?
    @UIState private var showing = false

    init(library: Library, selection: Binding<UUID?>, excluding: UUID? = nil) {
        self.library = library
        self._selection = selection
        self.excluding = excluding
    }

    var body: some View {
        let path = library.folderPath(selection)
        HStack(spacing: 8) {
            Text(OrganizationLayout.title).foregroundStyle(.secondary).fixedSize()
            Button { showing.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                    Text(path).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.caption)
                }
            }.accessibilityLabel(OrganizationLayout.title).accessibilityValue(path).help(path)
                .popover(isPresented: $showing) {
                    FolderChoices(rows: library.folderOptions(excluding: excluding), selected: selection) {
                        selection = $0
                        showing = false
                    }
                }
        }
    }
}

private struct FolderChoices: View {
    let rows: [Library.FolderOption]
    let selected: UUID?
    let choose: (UUID?) -> Void
    @UIState private var filter = ""

    var body: some View {
        let query = filter.clean
        let matches = Library.FolderOption.matching(rows, query: query)
        VStack(spacing: 8) {
            TextField("查找文件夹", text: $filter)
                .textFieldStyle(.roundedBorder)
                .onChange(of: filter) { _, query in
                    if query.count > Policy.maxQuery { filter = String(query.prefix(Policy.maxQuery)) }
                }
                .onSubmit { if matches.count == 1 { choose(matches[0].id) } }
            if matches.isEmpty { Text("没有匹配的文件夹").foregroundStyle(.secondary).padding() }
            else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(matches) { row in
                                let active = row.id == selected
                                let indent = min(row.depth, OrganizationLayout.visibleIndentLevels)
                                let path = row.compactPath
                                Button { choose(row.id) } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: row.id == nil ? "books.vertical" : "folder")
                                        if row.depth > indent {
                                            Text("第 \(row.depth) 层").font(.caption).foregroundStyle(.secondary).fixedSize()
                                        }
                                        Text(query.isEmpty ? row.name : path).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                        if active { Image(systemName: "checkmark") }
                                    }
                                    .padding(.leading, query.isEmpty ? CGFloat(indent) * OrganizationLayout.indent : 0)
                                    .padding(6).contentShape(Rectangle())
                                    .foregroundStyle(active ? Ink.accent : Ink.primary)
                                    .background(active ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
                                }.buttonStyle(.plain).help(path).accessibilityLabel(path)
                                    .accessibilityAddTraits(active ? .isSelected : [])
                            }
                        }
                    }.frame(maxHeight: OrganizationLayout.pickerHeight)
                        .onAppear { if selected != nil { proxy.scrollTo(selected, anchor: .center) } }
                }
            }
        }.padding(12).frame(width: OrganizationLayout.pickerWidth)
    }
}

struct TagField: View {
    @Binding var text: String
    var body: some View {
        TextField("标签，用逗号分隔", text: $text)
            .accessibilityLabel("标签")
            .help("支持逗号或井号分隔，每篇最多 \(Policy.maxTags) 个标签。")
    }
}

enum OrganizationAction {
    case create(parentID: UUID?)
    case renameFolder(UUID)
    case moveFolder(UUID)
    case removeFolder(UUID)
    case renameLibrary
    case moveDocuments(Set<UUID>)
    case addTags(Set<UUID>)
    case removeTags(Set<UUID>)

    var title: String {
        switch self {
        case .create: return "新建文件夹"
        case .renameFolder: return "重命名文件夹"
        case .moveFolder: return "移动文件夹"
        case .removeFolder: return "删除空文件夹"
        case .renameLibrary: return "重命名知识库"
        case .moveDocuments: return "移动文档"
        case .addTags: return "添加标签"
        case .removeTags: return "移除标签"
        }
    }

    fileprivate var folder: UUID? {
        switch self {
        case .renameFolder(let id), .removeFolder(let id), .moveFolder(let id): return id
        default: return nil
        }
    }

    fileprivate var documentIDs: Set<UUID> {
        switch self {
        case .moveDocuments(let ids), .addTags(let ids), .removeTags(let ids): return ids
        default: return []
        }
    }
}

extension OrganizationAction {
    func change(in library: Library, text: String, destination: UUID?) throws -> LibraryChange {
        func requireFolder(_ id: UUID) throws -> LibraryFolder {
            guard let row = library.folders.first(where: { $0.id == id }) else {
                throw Problem("文件夹已不存在，请刷新知识库。")
            }
            return row
        }
        func validateDestination(name: String, parent: UUID?, excluding id: UUID?) throws {
            let key = Organization.key(name)
            guard !library.folders.contains(where: {
                $0.id != id && $0.parentID == parent && Organization.key($0.name) == key
            }) else { throw Problem("当前目录内已有同名文件夹。") }
        }
        func selected(_ ids: Set<UUID>) throws -> [Document] {
            let result = library.documents.filter { ids.contains($0.id) }
            guard !ids.isEmpty, result.count == ids.count else { throw Problem("文档选择已变化，请重新选择。") }
            return result
        }

        switch self {
        case .create, .moveFolder, .moveDocuments:
            if let destination { _ = try requireFolder(destination) }
        default: break
        }

        switch self {
        case .create:
            let name = try Organization.folderName(text)
            try validateDestination(name: name, parent: destination, excluding: nil)
            return .create(LibraryFolder(name: name, parentID: destination))
        case let .renameFolder(id):
            let current = try requireFolder(id)
            let name = try Organization.folderName(text)
            guard name != current.name else { throw Problem("请输入新的文件夹名称。") }
            try validateDestination(name: name, parent: current.parentID, excluding: id)
            return .rename(id, name)
        case let .moveFolder(id):
            let current = try requireFolder(id)
            guard current.parentID != destination else { throw Problem("请选择新的上级文件夹。") }
            if let destination, library.descendantIDs(of: id).contains(destination) {
                throw Problem("不能将文件夹移入自身或子文件夹。")
            }
            try validateDestination(name: current.name, parent: destination, excluding: id)
            return .moveFolder(id, destination)
        case let .removeFolder(id):
            _ = try requireFolder(id)
            guard !library.documents.contains(where: { $0.folderID == id }),
                  !library.folders.contains(where: { $0.parentID == id }) else {
                throw Problem("此文件夹仍有文档或子文件夹，只能删除空文件夹。")
            }
            return .removeEmpty(id)
        case .renameLibrary:
            let name = try text.checked("知识库名称", limit: Policy.maxName)
            guard name != library.name else { throw Problem("请输入新的知识库名称。") }
            return .renameLibrary(name)
        case let .moveDocuments(ids):
            guard try selected(ids).contains(where: { $0.folderID != destination }) else {
                throw Problem("所选文档已在此位置。")
            }
            return .moveDocuments(ids, destination)
        case let .addTags(ids), let .removeTags(ids):
            let labels = try LibraryTags.parse(text)
            guard !labels.isEmpty else { throw Problem("至少需要一个标签。") }
            let docs = try selected(ids)
            let keys = Set(labels.map(Organization.key))
            if case .removeTags = self {
                let present = Set(docs.flatMap(\.tags).map(Organization.key))
                guard keys.isSubset(of: present) else { throw Problem("部分标签已不存在，请重新选择。") }
                return .removeTags(ids, labels)
            }
            var changed = false
            for document in docs {
                let before = Set(document.tags.map(Organization.key))
                let after = before.union(keys)
                guard after.count <= Policy.maxTags else {
                    throw Problem("「\(document.title)」添加后将超过 \(Policy.maxTags) 个标签。")
                }
                if before != after { changed = true }
            }
            guard changed else { throw Problem("所选文档已有这些标签。") }
            return .addTags(ids, labels)
        }
    }
}

struct OrganizationSheet: View {
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    let library: Library
    let action: OrganizationAction
    private let options: [String]
    private let initialName: String
    @UIState private var text: String
    @UIState private var destination: UUID?
    @UIState private var problem = ""
    @UIState private var applying = false
    @FocusState private var editing: Bool

    init(library: Library, action: OrganizationAction) {
        self.library = library
        self.action = action
        let folder = library.folders.first { $0.id == action.folder }
        var name = ""
        var target: UUID?
        var labels = [String]()
        switch action {
        case .create(let parentID): target = parentID
        case .renameLibrary: name = library.name
        case .renameFolder: name = folder?.name ?? ""
        case .moveFolder: target = folder?.parentID
        case .moveDocuments(let ids):
            let locations = Set(library.documents.filter { ids.contains($0.id) }.map(\.folderID))
            if locations.count == 1 { target = locations.first ?? nil }
        case .removeTags(let ids):
            labels = LibraryTags.options(library.documents.filter { ids.contains($0.id) })
        case .addTags: labels = LibraryTags.options(library.documents)
        case .removeFolder: break
        }
        initialName = name
        options = labels
        _text = UIState(initialValue: name)
        _destination = UIState(initialValue: target)
    }

    private var blocked: Bool {
        switch action {
        case .create, .addTags, .removeTags: return text.clean.isEmpty
        case .renameLibrary, .renameFolder: return text.clean.isEmpty || text.clean == initialName
        case .moveDocuments(let ids):
            return !library.documents.contains { ids.contains($0.id) && $0.folderID != destination }
        case .moveFolder(let id): return library.folders.first { $0.id == id }?.parentID == destination
        case .removeFolder(let id):
            return library.documents.contains { $0.folderID == id } || library.folders.contains { $0.parentID == id }
        }
    }

    private var context: String {
        if let id = action.folder { return library.name + " · " + library.folderPath(id) }
        if !action.documentIDs.isEmpty { return "\(library.name) · 已选 \(action.documentIDs.count) 篇文档" }
        return library.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: OrganizationLayout.spacing) {
            VStack(alignment: .leading, spacing: 5) {
                Text(action.title).font(.title2.weight(.semibold))
                Text(context).foregroundStyle(.secondary).lineLimit(OrganizationLayout.labelLines)
                    .truncationMode(.middle).help(context)
            }
            fields
            if !problem.isEmpty {
                Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                if applying { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if case .removeFolder = action {
                    Button("删除空文件夹", role: .destructive) { submit() }.disabled(blocked)
                } else {
                    Button("确认") { submit() }.keyboardShortcut(.defaultAction)
                        .themedPrimary().disabled(blocked)
                }
            }
        }
        .padding(OrganizationLayout.edge).frame(width: OrganizationLayout.sheetWidth)
        .disabled(workspace.inProgress || applying).interactiveDismissDisabled(applying)
        .onAppear { editing = true }
        .onChange(of: text) { _, _ in problem = "" }
        .onChange(of: destination) { _, _ in problem = "" }
    }

    @ViewBuilder private var fields: some View {
        switch action {
        case .create:
            TextField("文件夹名称", text: $text).focused($editing)
            FolderPicker(library: library, selection: $destination)
            hint(library.hierarchical ? LibraryLayoutPrompt.saveHint : LibraryLayoutPrompt.legacyHint)
        case .renameFolder:
            TextField("文件夹名称", text: $text).focused($editing)
            hint("文件夹内的文档、子文件夹和已有回链会保留。")
            hint(library.hierarchical ? LibraryLayoutPrompt.moveHint : LibraryLayoutPrompt.legacyHint)
        case .renameLibrary:
            TextField("知识库名称", text: $text).focused($editing)
            hint("修改知识库名称，磁盘上的文件夹名称保持不变。")
        case let .moveFolder(id):
            FolderPicker(library: library, selection: $destination, excluding: id)
            MCPDestinationNotice(library: library, folderID: destination, placement: .movingFolder(id))
            hint("文档和子文件夹会一起移动。")
            hint(library.hierarchical ? LibraryLayoutPrompt.moveHint : LibraryLayoutPrompt.legacyHint)
        case .moveDocuments:
            FolderPicker(library: library, selection: $destination)
            MCPDestinationNotice(library: library, folderID: destination)
            hint(library.hierarchical ? LibraryLayoutPrompt.moveHint : LibraryLayoutPrompt.legacyHint)
        case .removeFolder:
            if blocked {
                hint("此文件夹仍有文档或子文件夹，只能删除空文件夹。")
            } else {
                hint("将从知识库中删除这个空文件夹。")
            }
        case .addTags:
            TagField(text: $text).focused($editing)
            if !options.isEmpty { TagChoices(options: options, text: $text) }
            if !library.hierarchical { hint(Desktop.organizationNotice) }
            hint("每篇最多 \(Policy.maxTags) 个标签。已有标签会保留，重复项自动合并。")
        case .removeTags:
            if options.isEmpty { hint("所选文档没有可移除的标签。") }
            else {
                TagChoices(options: options, text: $text)
                hint("只从所选文档移除勾选的标签，其他文档保持不变。")
            }
        }
    }

    private func hint(_ value: String) -> some View {
        Text(value).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func submit() {
        guard !blocked, !applying, !workspace.inProgress else { return }
        do {
            let change = try action.change(in: library, text: text, destination: destination)
            applying = true
            Task {
                defer { applying = false }
                do { try await workspace.organize(change, in: library) }
                catch { problem = error.localizedDescription }
            }
        } catch { problem = error.localizedDescription }
    }
}

private struct TagChoices: View {
    let options: [String]
    @Binding var text: String
    @UIState private var filter = ""

    var body: some View {
        let labels = try? LibraryTags.parse(text)
        let keys = Set((labels ?? []).map(Organization.key))
        let term = filter.clean
        let matches = term.isEmpty ? options : options.filter { $0.localizedCaseInsensitiveContains(term) }
        VStack(alignment: .leading, spacing: 8) {
            if options.count > Policy.maxTags {
                TextField("筛选已有标签", text: $filter)
                    .onChange(of: filter) { _, value in
                        if value.count > Policy.maxQuery { filter = String(value.prefix(Policy.maxQuery)) }
                    }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(matches, id: \.self) { label in
                        let key = Organization.key(label)
                        let chosen = keys.contains(key)
                        Toggle(label, isOn: Binding(get: { chosen }, set: { on in
                            guard var list = labels else { return }
                            if on { list.append(label) } else { list.removeAll { Organization.key($0) == key } }
                            text = list.joined(separator: LibraryTags.separator)
                        }))
                        .toggleStyle(.checkbox).lineLimit(1).help(label)
                        .disabled(labels == nil || (!chosen && keys.count >= Policy.maxTags))
                    }
                }
            }.frame(maxHeight: OrganizationLayout.tagListHeight)
        }
    }
}
