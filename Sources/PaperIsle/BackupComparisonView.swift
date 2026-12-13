import SwiftUI
import IsleCore

/// Read-only, bounded-height inspector embedded by the recovery sheet.
struct BackupComparisonView: View {
    let comparison: BackupComparison

    var body: some View {
        ComparisonContents(comparison: comparison)
            .id(comparison.id)
    }
}

private enum ComparisonLayout {
    static let inset: CGFloat = 6
    static let compact: CGFloat = 3
    static let identifierLength = 8
    static let columnWidth: CGFloat = 206
    static let maxDetailHeight: CGFloat = 242
    static let separator = " → "
    static let listSeparator = "、"
}

private struct ComparisonContents: View {
    typealias Kind = BackupComparison.Kind
    typealias Status = BackupComparison.Status
    let comparison: BackupComparison
    @UIState private var kind: Kind
    @UIState private var status: Status

    init(comparison: BackupComparison) {
        self.comparison = comparison
        let useFolders = (comparison.documentChanges == .zero && comparison.folderChanges > .zero) ||
            (comparison.backup.documents.isEmpty && comparison.current.documents.isEmpty &&
             comparison.unchangedFolders > .zero)
        let kind: Kind = useFolders ? .folder : .document
        _kind = UIState(initialValue: kind)
        _status = UIState(initialValue: comparison.initialStatus(for: kind))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ComparisonLayout.inset) {
            HStack {
                let names = "备份「\(comparison.backup.name)」 → 当前库「\(comparison.current.name)」"
                Text(names).lineLimit(1).truncationMode(.middle).help(names)
                if comparison.renamed { Text("库名有变化").foregroundStyle(Ink.accent) }
                Spacer()
                Text(comparison.identical ? "内容相同" :
                        "差异共 \(comparison.documentChanges) 篇文档、\(comparison.folderChanges) 个文件夹")
                    .foregroundStyle(Ink.secondary).fixedSize()
            }.font(.callout)
            HStack {
                Picker("类型", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { key in Text(key.rawValue).tag(key) }
                }
                .fixedSize()
                .onChange(of: kind) { _, next in status = comparison.initialStatus(for: next) }
                Picker("差异", selection: $status) {
                    ForEach(Status.allCases, id: \.self) { key in
                        Text("\(key.rawValue) \(comparison.rows(kind, key).count)").tag(key)
                    }
                }
            }.pickerStyle(.segmented).labelsHidden()
            let rows = comparison.rows(kind, status)
            if rows.isEmpty {
                Text("此分类下没有\(kind.rawValue)").font(.callout).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(rows) { row in
                            ComparisonLine(comparison: comparison, kind: kind, row: row)
                            Divider()
                        }
                    }
                }.id([kind.rawValue, status.rawValue])
            }
        }
    }
}

private struct ComparisonLine: View {
    let comparison: BackupComparison
    let kind: BackupComparison.Kind
    let row: BackupComparison.Row
    @UIState private var showingDetails = false

    private func title(in snapshot: BackupComparison.Snapshot) -> String? {
        switch kind {
        case .document: snapshot.documents[row.id]?.title
        case .folder: snapshot.folders[row.id]?.name
        }
    }

    private func parent(in snapshot: BackupComparison.Snapshot) -> UUID? {
        switch kind {
        case .document: snapshot.documents[row.id]?.folderID
        case .folder: snapshot.folders[row.id]?.parentID
        }
    }

    private var fields: String {
        row.fields.map(\.rawValue).joined(separator: ComparisonLayout.listSeparator)
    }

    var body: some View {
        let before = comparison.backup
        let after = comparison.current
        let names = [title(in: before), title(in: after)].compactMap { $0 }
        let name = row.fields.contains(.title) ? names.joined(separator: ComparisonLayout.separator) : names.last ?? ""
        let location = row.fields.contains(.parent)
            ? [before.location(parent(in: before)), after.location(parent(in: after))].joined(separator: ComparisonLayout.separator)
            : title(in: after) == nil ? before.location(parent(in: before)) : after.location(parent(in: after))
        Button { showingDetails = true } label: {
            HStack(spacing: BrowserLayout.gap) {
                VStack(alignment: .leading, spacing: ComparisonLayout.compact) {
                    Text(name).font(.body).lineLimit(1).truncationMode(.middle)
                    Text(location).lineLimit(1).truncationMode(.head).foregroundStyle(Ink.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: ComparisonLayout.compact) {
                    if !fields.isEmpty { Text(fields).lineLimit(1).foregroundStyle(Ink.accent) }
                    Text(row.id.uuidString.prefix(ComparisonLayout.identifierLength))
                        .monospaced().foregroundStyle(Ink.secondary)
                }
                Image(systemName: "chevron.right").foregroundStyle(Ink.secondary)
            }
            .font(.caption)
            .padding(.vertical, ComparisonLayout.inset).padding(.horizontal, BrowserLayout.gap)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("查看备份与当前库的详情")
        .popover(isPresented: $showingDetails) {
            VStack(alignment: .leading, spacing: BrowserLayout.gap) {
                Text(row.id.uuidString).monospaced().foregroundStyle(Ink.secondary)
                if !fields.isEmpty { Text("变化项  \(fields)").foregroundStyle(Ink.accent) }
                ScrollView {
                    HStack(alignment: .top, spacing: BrowserLayout.gap) {
                        details("备份", in: before)
                        Divider()
                        details("当前库", in: after)
                    }
                }.frame(maxHeight: ComparisonLayout.maxDetailHeight)
            }
            .font(.callout).textSelection(.enabled).padding()
        }
    }

    private func details(_ label: String, in snapshot: BackupComparison.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: ComparisonLayout.inset) {
            Text(label).font(.headline)
            if let name = title(in: snapshot) {
                Text(name).bold()
                Text(snapshot.location(parent(in: snapshot))).foregroundStyle(Ink.secondary)
                if let parent = parent(in: snapshot) {
                    Text("上级 \(parent.uuidString)").font(.caption).foregroundStyle(Ink.secondary)
                }
                if let doc = snapshot.documents[row.id] {
                    Text(doc.modified.formatted(date: .numeric, time: .standard))
                    Text("正文 \(doc.body.utf8.count) 字节  ·  原件 \(doc.sources.count) 份")
                    if let excerpt = comparison.bodyExcerpt(for: row, in: snapshot), !excerpt.isEmpty {
                        Text("首处变化附近").font(.caption).foregroundStyle(Ink.secondary)
                        Text(verbatim: excerpt)
                    }
                    if let rank = doc.position { Text("排序 \(rank + 1)") }
                    if !doc.tags.isEmpty { Text(doc.tags.joined(separator: ComparisonLayout.listSeparator)) }
                    ForEach(doc.attributes.keys.sorted(), id: \.self) { key in
                        Text("\(key)  \(doc.attributes[key] ?? "")")
                    }
                    ForEach(doc.sources) { source in
                        Text(source.name).bold()
                        Text(source.id.uuidString).font(.caption.monospaced())
                        Text(source.digest).font(.caption.monospaced())
                    }
                    ForEach(doc.references.keys.sorted(), id: \.self) { key in
                        Text("\(key) → \(doc.references[key]?.uuidString ?? "")").font(.caption)
                    }
                } else if let profile = snapshot.folders[row.id]?.profile {
                    Label(profile.color.rawValue, systemImage: profile.icon.rawValue)
                    if let rank = profile.order { Text("排序 \(rank + 1)") }
                    if !profile.owner.isEmpty { Text("维护人  \(profile.owner)") }
                    if !profile.summary.isEmpty { Text(profile.summary) }
                }
            } else {
                Text("不存在").foregroundStyle(Ink.secondary)
            }
        }.frame(width: ComparisonLayout.columnWidth, alignment: .leading)
    }
}
