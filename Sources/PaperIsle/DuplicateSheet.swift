import SwiftUI
import IsleCore

private enum ReviewLayout {
    static let sheet = CGSize(width: 816, height: 518)
    static let inset: CGFloat = 18
    static let gap: CGFloat = 10
    static let small: CGFloat = 4
    static let radius: CGFloat = 6
    static let listWidth: CGFloat = 195
    static let pickerWidth: CGFloat = 245
    static let rowHeight: CGFloat = 46
    static let roleWidth: CGFloat = 22
    static let visibleRows = 3
    static let titleLines = 2
    static let digestPrefix = 12
    static let idPrefix = 8
    static let separator = " · "
    static let sideA = "A"
    static let sideB = "B"
    static let choose = "仅检查本库"
    static let cross = "跨库仅对比。移除前需在对应知识库中单独检查。"
    static let missing = "知识库未连接，请关闭窗口并刷新。"
    static let readOnly = "只读知识库，仅供核对。"
}

struct DuplicateSheet: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    @Environment(\.dismiss) private var dismiss
    @UIState private var comparisonID: UUID?
    @UIState private var report: DuplicateReport?
    @UIState private var kind = DuplicateKind.body
    @UIState private var selection: DuplicateGroup.ID?
    @UIState private var issue = ""

    private struct Input: Equatable {
        let target: UUID?
        let primary: DuplicateSnapshot?
        let other: DuplicateSnapshot?
    }

    var body: some View {
        let primary = model.shelves.first { $0.id == shelf.id }
        let other = model.shelves.first { $0.id == comparisonID }
        let input = Input(target: comparisonID, primary: primary.map(DuplicateSnapshot.init),
                          other: other.map(DuplicateSnapshot.init))
        VStack(alignment: .leading, spacing: ReviewLayout.gap) {
            HStack {
                Text("重复资料").font(.title2.weight(.semibold))
                Text(primary?.displayName ?? shelf.displayName).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Picker("检查范围", selection: $comparisonID) {
                    Text(ReviewLayout.choose).tag(UUID?.none)
                    ForEach(model.shelves.filter { $0.id != shelf.id }) { item in
                        Text("与「\(item.displayName)」对比").tag(Optional(item.id))
                    }
                    if let comparisonID, other == nil { Text("对比库已断开").tag(Optional(comparisonID)) }
                }.labelsHidden().frame(maxWidth: ReviewLayout.pickerWidth)
            }
            Divider()
            if !issue.isEmpty {
                BlankState(symbol: "exclamationmark.triangle", title: "无法完成检查", detail: issue)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report, input.primary != nil, report.index.snapshots == [input.primary, input.other].compactMap({ $0 }),
                      input.target == input.other?.id {
                results(report).id(report.index.snapshots.map(\.revision))
            } else {
                ProgressView("正在核对正文与原件…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Text(comparisonID != nil ? ReviewLayout.cross : (primary?.mode.writable == true
                    ? "仅在确认后移除 B，文档内容和引用不会自动合并。" : ReviewLayout.readOnly))
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if model.inProgress { ProgressView().controlSize(.small) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(ReviewLayout.inset).frame(width: ReviewLayout.sheet.width, height: ReviewLayout.sheet.height)
        .disabled(model.inProgress).interactiveDismissDisabled(model.inProgress)
        .task(id: input) { await inspect(primary, other: other, requested: input.target) }
    }

    @ViewBuilder private func results(_ report: DuplicateReport) -> some View {
        let groups = report.index.groups[kind] ?? []
        let group = groups.first { $0.id == selection } ?? groups.first
        Picker("重复类型", selection: $kind) {
            ForEach(DuplicateKind.allCases, id: \.self) { option in
                Text("\(option.rawValue)  \(report.index.groups[option]?.count ?? 0) 组").tag(option)
            }
        }.pickerStyle(.segmented).labelsHidden()
        Text(kind.explanation).font(.callout).foregroundStyle(.secondary)
        if let group {
            HStack(alignment: .top, spacing: ReviewLayout.gap) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: ReviewLayout.small) {
                        ForEach(groups) { row in
                            Button { selection = row.id } label: {
                                VStack(alignment: .leading, spacing: ReviewLayout.small) {
                                    Text(row.title).lineLimit(ReviewLayout.titleLines).truncationMode(.middle)
                                    Text("\(row.members.count) 篇文档").font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(ReviewLayout.gap)
                                    .background(row.id == group.id ? Ink.selected : .clear,
                                                in: RoundedRectangle(cornerRadius: ReviewLayout.radius))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).help(row.title)
                        }
                    }
                }.frame(width: ReviewLayout.listWidth).id(kind)
                Divider()
                DuplicateReview(model: model, report: report, group: group)
                    .id(group.id)
            }
        } else {
            BlankState(symbol: "doc.on.doc", title: "未发现\(kind.rawValue)",
                       detail: report.index.comparingLibraries ? "仅展示两个库都有匹配项的组。" : "已检查当前库和全部子目录。")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func inspect(_ primary: Shelf?, other: Shelf?, requested: UUID?) async {
        let initial = report == nil || report?.index.snapshots.last?.id != (requested ?? primary?.id)
        issue = ""
        report = nil
        guard let primary, other?.id == requested else { issue = ReviewLayout.missing; return }
        let task = Task.detached(priority: .userInitiated) { try DuplicateReport(primary, other: other) }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            if initial || result.index.groups[kind] == nil {
                kind = DuplicateKind.allCases.first { result.index.groups[$0] != nil } ?? .body
                selection = nil
            }
            report = result
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

private struct DuplicateReview: View {
    private struct Pair: Equatable {
        var a: EntryKey
        var b: EntryKey
    }

    @ObservedObject var model: Workspace
    let report: DuplicateReport
    let group: DuplicateGroup
    @UIState private var selected: Pair?
    @UIState private var preview: (pair: Pair, diff: DuplicateComparison)?
    @UIState private var confirming: Pair?
    @UIState private var issue = ""

    private var pair: Pair? {
        if let selected { return selected }
        guard let first = group.members.first,
              let second = group.members.first(where: {
                  report.index.comparingLibraries ? $0.library != first.library : $0 != first
              }) else { return nil }
        return Pair(a: first, b: second)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ReviewLayout.gap) {
            if let pair, let a = report.index.entries[pair.a], let b = report.index.entries[pair.b] {
                if group.id.kind == .source, let storage = report.storage[group.id.identity] {
                    let bytes = ByteCountFormatter.string(fromByteCount: Int64(storage.bytes), countStyle: .binary)
                    Text("\(storage.references) 篇引用　\(storage.files) 份库内文件　合计 \(bytes)")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                documents(pair)
                Divider()
                HStack {
                    Text("A　\(a.doc.title)　/　B　\(b.doc.title)").font(.headline).lineLimit(1)
                        .help("A　\(a.doc.title)　\(location(a))\nB　\(b.doc.title)　\(location(b))")
                    Spacer()
                    if !report.index.comparingLibraries {
                        Button("交换 A / B") { selected = Pair(a: pair.b, b: pair.a) }.controlSize(.small)
                    }
                    if b.mode.writable && !report.index.comparingLibraries {
                        Button("将 B 移入回收站…", role: .destructive) { confirming = pair }
                            .disabled(preview?.pair != pair).controlSize(.small)
                    }
                }
                if let preview, preview.pair == pair {
                    changes(preview.diff).id(pair.b)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !issue.isEmpty { Text(issue).foregroundStyle(.red).lineLimit(ReviewLayout.titleLines) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: pair) { await compare() }
        .alert("将文档 B 移到本机回收站？",
               isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
               presenting: confirming) { request in
            Button("取消", role: .cancel) {}
            Button("移入回收站", role: .destructive) { remove(request) }
        } message: { request in
            if let entry = report.index.entries[request.b] {
                let links = report.index.incoming[request.b] ?? 0
                Text("「\(entry.doc.title)」\n\(location(entry))\n本库有 \(links) 篇文档引用 B。移除后链接可能失效，其他读者也会看到变更。原件有其他引用时仍保留。可在“文件 → 回收站”恢复。")
            }
        }
    }

    private func documents(_ pair: Pair) -> some View {
        let height = CGFloat(min(group.members.count, ReviewLayout.visibleRows)) * ReviewLayout.rowHeight
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(group.members, id: \.self) { key in
                    if let entry = report.index.entries[key] {
                        let role = pair.a == key ? ReviewLayout.sideA : (pair.b == key ? ReviewLayout.sideB : "")
                        let description = location(entry)
                        HStack(spacing: ReviewLayout.small) {
                            Button {
                                if report.index.comparingLibraries {
                                    selected = key.library == pair.a.library ? Pair(a: key, b: pair.b) : Pair(a: pair.a, b: key)
                                } else if key != pair.a { selected = Pair(a: pair.a, b: key) }
                            } label: {
                                HStack(spacing: ReviewLayout.small) {
                                    Text(role).bold().foregroundStyle(Ink.accent).frame(width: ReviewLayout.roleWidth)
                                    VStack(alignment: .leading, spacing: ReviewLayout.small) {
                                        Text(entry.doc.title).lineLimit(1)
                                        Text(description).font(.caption).lineLimit(1).truncationMode(.middle)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Text("被 \(report.index.incoming[key] ?? 0) 篇链接").font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(entry.doc.title + ReviewLayout.separator + description)
                            IconButton("book", "打开阅读") { open(key) }
                            if entry.mode.writable && !report.index.comparingLibraries {
                                IconButton("pencil", "编辑文档") { open(key, editing: true) }
                            }
                        }.frame(height: ReviewLayout.rowHeight)
                            .background(role.isEmpty ? .clear : Ink.selected, in: RoundedRectangle(cornerRadius: ReviewLayout.radius))
                    }
                }
            }
        }.frame(height: height)
    }

    private func location(_ entry: Entry) -> String {
        let path = model.indexes[entry.id.library]?.compactPath(to: entry.doc.folderID) ?? ""
        let date = entry.doc.modified.formatted(date: .numeric, time: .shortened)
        return [entry.libraryName, path, date, String(entry.doc.id.uuidString.prefix(ReviewLayout.idPrefix))]
            .filter { !$0.isEmpty }.joined(separator: ReviewLayout.separator)
    }

    private func changes(_ diff: DuplicateComparison) -> some View {
        let changes = diff.changes
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: ReviewLayout.small) {
                if !diff.attachments.isEmpty {
                    Text("原件").font(.callout.weight(.semibold))
                    ForEach(diff.attachments) { attachment in
                        let description = attachment.left == attachment.right
                            ? "A、B 内容相同　" + (attachment.left ?? "")
                            : "A　\(attachment.left ?? "无")　　B　\(attachment.right ?? "无")"
                        Text(description + ReviewLayout.separator + attachment.id.prefix(ReviewLayout.digestPrefix))
                            .font(.callout).help(attachment.id)
                    }
                    if diff.sourceOrderChanged {
                        Text("原件内容相同，排列顺序不同。").font(.callout).foregroundStyle(.secondary)
                    }
                    Divider()
                }
                ForEach(changes.fields) { field in
                    Text(field.label).font(.callout.weight(.semibold))
                    Text("A　" + field.old)
                    Text("B　" + field.new)
                    Divider()
                }
                if changes.lines.isEmpty {
                    Text(changes.previous.body.isEmpty ? "两篇均无正文。" : "两篇正文完全一致。")
                } else {
                    Text(changes.grouped ? "正文 · 仅列变化区段" : "正文").font(.callout.weight(.semibold))
                    ForEach(changes.lines) { line in
                        let side = line.kind == .same ? "" : (line.kind == .removed ? ReviewLayout.sideA : ReviewLayout.sideB)
                        HStack(alignment: .top, spacing: ReviewLayout.small) {
                            Text(side).bold().foregroundStyle(line.kind == .removed ? Ink.accent : Ink.secondary)
                                .frame(width: ReviewLayout.roleWidth)
                            Text(line.content).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
    }

    private func compare() async {
        guard let pair, let a = report.index.entries[pair.a], let b = report.index.entries[pair.b] else { return }
        issue = ""
        let task = Task.detached(priority: .userInitiated) { DuplicateComparison(a.doc, b.doc) }
        let value = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        if !Task.isCancelled, self.pair == pair { preview = (pair, value) }
    }

    private func open(_ key: EntryKey, editing: Bool = false) {
        do {
            let entry = try report.index.resolve(key, in: model.shelves, writing: editing)
            if editing { model.edit(entry) }
            else { model.panel = nil; model.navigate(entry.id) }
        } catch { issue = error.localizedDescription }
    }

    private func remove(_ request: Pair) {
        Task {
            do {
                guard request == pair, request == preview?.pair else { throw Problem("对比项已变化，请重新核对。") }
                let entry = try report.removalTarget(request.b, comparedWith: request.a, group: group.id, in: model.shelves)
                try await model.removeDocument(entry)
            } catch { issue = error.localizedDescription }
        }
    }
}
