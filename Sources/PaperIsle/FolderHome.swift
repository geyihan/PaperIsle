import SwiftUI
import IsleCore

extension FolderColor {
    var ink: Color {
        switch self {
        case .standard: return Ink.accent
        case .cinnabar: return .red
        case .ochre: return .orange
        case .green: return .green
        case .blue: return .blue
        case .purple: return .purple
        }
    }
}

struct FolderProfileSheet: View {
    let library: Library
    let folder: LibraryFolder
    @UIState private var value: FolderProfile
    @UIState private var error = ""
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss

    init(library: Library, folder: LibraryFolder) {
        self.library = library
        self.folder = folder
        _value = UIState(initialValue: folder.profile ?? FolderProfile())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(folder.name, systemImage: value.icon.rawValue)
                .font(.title2.weight(.semibold)).foregroundStyle(value.color.ink).lineLimit(1)
            Form {
                TextField("简介", text: $value.summary, prompt: Text("这个目录收录什么资料"))
                TextField("维护人", text: $value.owner, prompt: Text("姓名或团队"))
                LabeledContent("图标") {
                    ForEach(FolderIcon.allCases, id: \.self) { icon in
                        Button { value.icon = icon } label: {
                            Image(systemName: icon.rawValue).frame(width: 25, height: 26)
                                .background(value.icon == icon ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain).foregroundStyle(value.icon == icon ? value.color.ink : Ink.secondary)
                    }
                }
                Picker("颜色", selection: $value.color) {
                    ForEach(FolderColor.allCases, id: \.self) { color in
                        Text(color.rawValue).tag(color)
                    }
                }.pickerStyle(.segmented)
            }
            if !model.local.placeIcon(in: Scope.folder(library.id, folder.id)).isEmpty {
                Text(PlaceIconUI.sharedNote).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("目录简介和维护人会随普通选集及整库共享。\(Desktop.enrichedNotice)")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Button("恢复默认外观") { value.color = .standard; value.icon = .folder }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    value.summary = value.summary.clean
                    value.owner = value.owner.clean
                    Task {
                        do { try await model.organize(.editFolder(folder.id, value), in: library) }
                        catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 478).disabled(model.inProgress).interactiveDismissDisabled(model.inProgress)
    }
}

struct TrashFolderSheet: View {
    let library: Library
    let folder: LibraryFolder
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var problem = ""

    var body: some View {
        let ids = library.descendantIDs(of: folder.id)
        let docs = library.documents.filter { $0.folderID.map(ids.contains) ?? false }
        VStack(alignment: .leading, spacing: 15) {
            Label("将「\(folder.name)」移入回收站？", systemImage: "trash").font(.headline)
            Text("将移除 \(ids.count) 个文件夹、\(docs.count) 篇文档及其独占的原件副本。其他文档引用的资料仍会保留。")
            Text("本机先保存完整副本。以后可从回收站恢复整个目录。共享文件夹中的变动会影响其他读取者。")
                .font(.callout).foregroundStyle(.secondary)
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                if model.inProgress { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("移入回收站", role: .destructive) {
                    Task {
                        do { try await model.removeFolder(folder, from: library) }
                        catch { problem = error.localizedDescription }
                    }
                }
            }
        }.padding(22).frame(width: 430).fixedSize(horizontal: false, vertical: true)
            .disabled(model.inProgress).interactiveDismissDisabled(model.inProgress)
    }
}

struct FolderShortcutRows: View {
    private typealias Labels = FolderBrowsePolicy
    @ObservedObject var model: Workspace
    let folderID: UUID
    let links: [Entry]

    var body: some View {
        ForEach(links) { entry in
            HStack {
                Button {
                    if model.showingHome {
                        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
                        model.openFolderShortcut(entry, folder: folderID, opening: TabOpening(modifiers: flags))
                    } else { model.navigate(entry.id) }
                } label: {
                    Label(entry.doc.title, systemImage: FolderPageLayout.shortcutIcon)
                        .lineLimit(FolderPageLayout.single)
                }.help(Labels.openShortcut + Labels.separator + model.searchPath(for: entry))
                Spacer()
                Button {
                    model.update { $0.shortcuts?.remove(.init(entry: entry.id, folder: folderID)) }
                } label: { Image(systemName: FolderPageLayout.removeIcon).font(.caption) }
                    .help(Labels.removeShortcut).accessibilityLabel(Labels.removeShortcut)
            }
        }
    }
}

struct FolderHome: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let folder: LibraryFolder
    @AppStorage("PaperIsle.folderHomeExpanded") private var open = true

    var body: some View {
        let profile = folder.profile ?? FolderProfile()
        let important = model.results.filter { model.local.favorites.contains($0.id) }
        let latest = model.results.sorted { $0.doc.modified > $1.doc.modified }
        let links = model.local.shortcutEntries(in: shelf, folderID: folder.id)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { open.toggle() } label: {
                    HStack {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2)
                        Text("文件夹首页").font(.callout.weight(.medium))
                    }
                }
                if !profile.owner.isEmpty {
                    Label(profile.owner, systemImage: "person").lineLimit(1).help("维护人")
                }
                Spacer()
                if shelf.mode.writable {
                    Button("编辑首页") { model.panel = .folderInfo(shelf.library, folder) }.foregroundStyle(Ink.accent)
                }
            }.font(.callout).foregroundStyle(Ink.secondary)
            if open {
                if !profile.summary.isEmpty {
                    Text(profile.summary).lineLimit(3).help(profile.summary).textSelection(.enabled)
                }
                if !links.isEmpty {
                    FolderShortcutRows(model: model, folderID: folder.id, links: links)
                }
                if !important.isEmpty { row("本机收藏", items: important) }
                if !latest.isEmpty { row("最近更新", items: latest) }
                if profile.summary.isEmpty && latest.isEmpty && links.isEmpty {
                    Text("目录说明、重要文档和最近更新会显示在这里。").foregroundStyle(Ink.secondary).font(.callout)
                }
            }
        }
        .buttonStyle(.plain).padding(.vertical, 13).padding(.horizontal, BrowserLayout.inset)
        .background(Ink.chrome).overlay(alignment: .bottom) { Divider() }
    }

    private func row(_ title: String, items: [Entry]) -> some View {
        HStack(spacing: 15) {
            Text(title).foregroundStyle(Ink.secondary).fixedSize()
            ForEach(items.prefix(BrowserLayout.homeLinks)) { entry in
                Button(entry.doc.title) { model.choose(entry.id) }
                    .lineLimit(1).help(entry.doc.title)
            }
            Spacer(minLength: 0)
        }.font(.callout)
    }
}

struct FolderJump: View {
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var query = ""
    @UIState private var groups = [GroupInfo]()
    @FocusState private var typing: Bool
    private struct GroupInfo: Identifiable {
        let id: UUID
        let name: String
        let rows: [Library.FolderOption]
    }

    private func icon(library: UUID, folder: UUID?) -> some View {
        let profile = folder.flatMap { model.indexes[library]?.byID[$0]?.profile }
        let rootSymbol = folder == nil ? model.shelves.first(where: { $0.id == library })?.mode.placeSymbol : nil
        let display = model.placeIcon(.place(library, folder),
                                      defaultSymbol: rootSymbol ?? (profile?.icon ?? .folder).rawValue,
                                      defaultTint: profile?.color.ink ?? Ink.accent)
        return BrowserPlaceIcon(display: display, fallbackSymbol: FolderIcon.folder.rawValue)
            .foregroundStyle(Ink.accent)
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("查找文件夹，支持 上级/下级", text: $query)
                    .textFieldStyle(.plain).font(.title3).focused($typing)
                    .onChange(of: query) { _, text in
                        if text.count > Policy.maxQuery { query = String(text.prefix(Policy.maxQuery)) }
                    }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            let hits = groups.compactMap { item -> GroupInfo? in
                let rows = Library.FolderOption.matching(item.rows, query: query, includingDescendants: false)
                return rows.isEmpty ? nil : GroupInfo(id: item.id, name: item.name, rows: rows)
            }
            if hits.isEmpty {
                BlankState(symbol: "folder", title: "没有匹配的目录", detail: "在所有已挂载的知识库中查找。")
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(hits) { item in
                            Text(item.name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.top, 8)
                            ForEach(item.rows) { row in
                                Button {
                                    model.openFolder(.place(item.id, row.id))
                                    dismiss()
                                } label: {
                                    HStack {
                                        icon(library: item.id, folder: row.id)
                                        Text(row.compactPath).truncationMode(.middle).lineLimit(1)
                                        Spacer()
                                        if row.depth > BrowserLayout.previewDepth {
                                            Text("第 \(row.depth) 层").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.frame(height: 26).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }.id(query)
            }
        }.padding(20).frame(width: 510, height: 382)
        .onAppear {
            typing = true
            groups = model.shelves.map { .init(id: $0.id, name: $0.displayName, rows: $0.library.folderOptions()) }
        }
    }
}
