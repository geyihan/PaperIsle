import SwiftUI
import OSLog
import IsleCore
import IsleStorage

private enum LinkRepairLayout {
    static let width: CGFloat = 778
    static let height: CGFloat = 494
    static let listWidth: CGFloat = 314
    static let labelHeight: CGFloat = 242
    static let inset: CGFloat = 18
    static let gap: CGFloat = 10
    static let compact: CGFloat = 4
    static let excerptLines = 3
    static let search = "搜索标题、标签、近级目录或标识"
    static let log = Logger(subsystem: Policy.subsystem, category: "link-repair")
}

struct LinkRepairSheet: View {
    private typealias Layout = LinkRepairLayout
    private typealias Row = LinkRepairDirectory.Candidate

    @ObservedObject var model: Workspace
    let request: LinkRequest
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var directory: LinkRepairDirectory?
    @UIState private var catalogError: String?
    @UIState private var label = ""
    @UIState private var choosingLabel = false
    @UIState private var query = ""
    @UIState private var rows: [Row] = []
    @UIState private var loaded: Filter?
    @UIState private var searchError: String?
    @UIState private var selection: UUID?
    @UIState private var prepared: Choice?
    @UIState private var proposal: LinkProposal?
    @UIState private var previewError: String?
    @UIState private var saveError: String?
    @UIState private var saving = false

    private struct Filter: Equatable {
        let query: String
        let preferred: String
    }

    private struct Choice: Equatable {
        let id: UUID
        let label: String
    }

    private var filter: Filter { Filter(query: query, preferred: connecting ? "" : label) }
    private var choice: Choice? {
        guard loaded == filter, searchError == nil, let selection else { return nil }
        return Choice(id: selection, label: label)
    }
    private var connecting: Bool { request.mode == .connect }
    private var active: Shelf? { model.shelves.first { $0.id == request.entry.library.id } }
    private var busy: Bool { saving || model.inProgress }
    private var current: LinkProposal? {
        guard let choice, prepared == choice, directory?.matches(active) == true else { return nil }
        return proposal
    }

    private var conflict: String? {
        guard let key = current?.source.id else { return nil }
        guard let drafts = model.drafts else { return DraftPolicy.unavailable.message }
        if drafts.items.contains(where: { $0.existing && $0.libraryID == key.library && $0.documentID == key.document }) {
            return InlineEdit.conflict.message
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(connecting ? "添加引用" : "调整链接").font(.title2.weight(.semibold))
                Spacer()
                Text(request.entry.libraryName).foregroundStyle(Ink.secondary).lineLimit(1)
            }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let issue = saveError ?? conflict {
                    Text(issue).foregroundStyle(Ink.accent).lineLimit(2).help(issue)
                } else {
                    Text("只修改来源文档，可从来源文档的版本历史恢复。").foregroundStyle(Ink.secondary)
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(current?.preview.appended == true ? "确认添加" : "确认绑定") { save() }
                    .themedPrimary()
                    .disabled(busy || current == nil || conflict != nil)
            }.font(.callout)
        }
        .padding(Layout.inset).frame(width: Layout.width, height: Layout.height)
        .paperPanelBackground()
        .interactiveDismissDisabled(saving)
        .task { await prepare() }
    }

    @ViewBuilder private var content: some View {
        if !request.entry.mode.writable {
            Text("当前知识库只读，无法改动链接。").foregroundStyle(Ink.secondary)
        } else if let catalogError {
            Text(catalogError).foregroundStyle(Ink.accent)
        } else if let directory {
            if !directory.matches(active) {
                Text(LinkRepairDirectory.Limits.changed.message).foregroundStyle(Ink.accent)
            } else if directory.documents.count < 2 {
                BlankState(symbol: "doc.on.doc", title: "没有其他可选文档", detail: "链接需要同一知识库中的两篇不同文档。")
            } else {
                HStack(alignment: .top, spacing: Layout.inset) {
                    candidates(directory).frame(width: Layout.listWidth)
                    Divider()
                    preview(directory).frame(maxWidth: .infinity, alignment: .leading)
                }.disabled(busy)
            }
        } else {
            ProgressView("正在检查链接…").controlSize(.small)
        }
    }

    private func candidates(_ directory: LinkRepairDirectory) -> some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(connecting ? "选择来源文档" : "选择目标文档").font(.headline)
                Spacer()
                if loaded == filter, searchError == nil {
                    Text("\(rows.count) 篇").foregroundStyle(Ink.secondary).monospacedDigit()
                }
            }
            TextField(Layout.search, text: $query).textFieldStyle(.roundedBorder)
            if loaded != filter {
                ProgressView().controlSize(.small)
            } else if let searchError {
                Text(searchError).foregroundStyle(Ink.accent)
            } else if rows.isEmpty {
                Text("没有匹配的文档").foregroundStyle(Ink.secondary)
            } else {
                List(rows, selection: $selection) { row in
                    VStack(alignment: .leading, spacing: Layout.compact) {
                        Text(row.document.title).lineLimit(1).truncationMode(.middle)
                        HStack {
                            Text(row.path).lineLimit(1).truncationMode(.head)
                            Spacer()
                            Text(row.identifier).monospaced().lineLimit(1).truncationMode(.middle)
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    .help(identity(row)).contentShape(Rectangle()).tag(row.id)
                }.listStyle(.inset).id(filter.query)
            }
            Spacer(minLength: .zero)
        }
        .task(id: filter) { await search(filter, in: directory) }
    }

    private func preview(_ directory: LinkRepairDirectory) -> some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            if let fixed = directory.documents[request.entry.doc.id] {
                identityRow(fixed, role: connecting ? "目标" : "来源")
            }
            HStack {
                Text("链接文字").foregroundStyle(Ink.secondary)
                if connecting {
                    TextField("正文中显示的文字", text: $label).textFieldStyle(.roundedBorder)
                } else {
                    Button {
                        choosingLabel = true
                    } label: {
                        HStack {
                            Text(label).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                        }
                    }
                    .help(label).popover(isPresented: $choosingLabel) {
                        labelOptions(directory)
                    }
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Layout.gap) {
                    if let choice, let row = directory.documents[choice.id] {
                        identityRow(row, role: connecting ? "来源" : "目标")
                        let selected = Entry(library: request.entry.library, mode: request.entry.mode, doc: row.document)
                        let text = selected.excerpt(for: "")
                        if !text.isEmpty {
                            Text(text).font(.callout).lineLimit(Layout.excerptLines).foregroundStyle(Ink.secondary)
                        }
                        if prepared != choice {
                            ProgressView("正在核对…").controlSize(.small)
                        } else if let previewError {
                            Text(previewError).foregroundStyle(Ink.accent)
                        } else if let current {
                            impact(current.preview, in: directory)
                        }
                    } else {
                        Text(connecting ? "选择一篇来源文档，预览将要添加的引用。" : "选择目标文档，预览受影响的链接。")
                            .foregroundStyle(Ink.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }.task(id: choice) { await review(choice, in: directory) }
    }

    private func labelOptions(_ directory: LinkRepairDirectory) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Layout.gap) {
                ForEach(directory.labels, id: \.self) { name in
                    Button {
                        label = name
                        choosingLabel = false
                    } label: {
                        HStack {
                            Text(name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if let id = request.entry.doc.references[name] {
                                Text(directory.documents[id] == nil ? "目标失效" : "已绑定").foregroundStyle(.secondary)
                            } else {
                                Text("未绑定").foregroundStyle(.secondary)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(name)
                }
            }.padding(Layout.gap)
        }.frame(width: Layout.listWidth, height: Layout.labelHeight)
    }

    private func identity(_ row: Row) -> String {
        row.path + " / " + row.document.title + " · " + row.identifier
    }

    private func identityRow(_ row: Row, role: String) -> some View {
        VStack(alignment: .leading, spacing: Layout.compact) {
            HStack {
                Text(role).foregroundStyle(Ink.secondary)
                Text(row.document.title).font(.headline).lineLimit(1).truncationMode(.middle)
            }
            Text(row.path + " · " + row.identifier).font(.caption).foregroundStyle(Ink.secondary)
                .lineLimit(1).truncationMode(.head)
        }.help(identity(row))
    }

    @ViewBuilder private func impact(_ value: WikiLinks.Preview, in directory: LinkRepairDirectory) -> some View {
        Divider()
        Text("变更预览").font(.headline)
        if value.appended {
            Text("在来源文档末尾新增一段，保留现有正文和链接。")
            Text("[[\(value.label)]]").monospaced().foregroundStyle(Ink.accent)
        } else {
            if let prior = value.priorID {
                if let old = directory.documents[prior] {
                    identityRow(old, role: "原目标")
                } else {
                    Text("原目标已失效 · \(prior.uuidString)").foregroundStyle(Ink.secondary).font(.caption)
                }
            } else {
                Text("原链接尚未绑定。").foregroundStyle(Ink.secondary)
            }
            Text("来源中的 \(value.occurrences) 处 [[\(value.label)]] 将指向所选目标。原文字和正文修改时间保持不变。")
        }
    }

    @MainActor private func prepare() async {
        let entry = request.entry, mode = request.mode
        guard entry.mode.writable else { return }
        let index = model.indexes[entry.library.id]
        let work = Task.detached(priority: .userInitiated) {
            try LinkRepairDirectory(entry: entry, mode: mode, index: index)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                onCancel: { work.cancel() })
            try Task.checkCancellation()
            label = result.initialLabel
            directory = result
            Layout.log.info("Loaded link repair candidates \(result.documents.count, privacy: .public)")
        } catch {
            guard !Task.isCancelled else { return }
            catalogError = error.localizedDescription
            Layout.log.error("Invalid link repair request")
        }
    }

    @MainActor private func search(_ input: Filter, in directory: LinkRepairDirectory) async {
        selection = nil
        saveError = nil
        let work = Task.detached(priority: .userInitiated) {
            if !input.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            return try directory.candidates(query: input.query, label: input.preferred)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                onCancel: { work.cancel() })
            guard !Task.isCancelled, input == filter else { return }
            rows = result
            searchError = nil
        } catch {
            guard !Task.isCancelled, input == filter else { return }
            rows = []
            searchError = error.localizedDescription
            Layout.log.error("Rejected link repair filter")
        }
        loaded = input
    }

    @MainActor private func review(_ input: Choice?, in directory: LinkRepairDirectory) async {
        proposal = nil
        saveError = nil
        previewError = nil
        prepared = nil
        guard let input, rows.contains(where: { $0.id == input.id }) else { return }
        let work = Task.detached(priority: .userInitiated) {
            if directory.connecting { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            return try directory.proposal(for: input.id, label: input.label)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                onCancel: { work.cancel() })
            guard !Task.isCancelled, input == choice else { return }
            proposal = result
        } catch {
            guard !Task.isCancelled, input == choice else { return }
            previewError = error.localizedDescription
            Layout.log.debug("Link repair preview unavailable")
        }
        prepared = input
    }

    private func save() {
        guard !busy, let current, conflict == nil else { return }
        saving = true
        saveError = nil
        Task {
            defer { saving = false }
            do {
                try await model.saveLink(current)
                dismiss()
                onSaved()
            } catch {
                saveError = error.localizedDescription
                Layout.log.error("Link repair failed")
            }
        }
    }
}
