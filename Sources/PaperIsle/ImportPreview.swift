import SwiftUI
import IsleCore
import IsleStorage

private enum ImportLayout {
    static let width: CGFloat = 694
    static let height: CGFloat = 482
    static let inset: CGFloat = 20
    static let spacing: CGFloat = 12
    static let compactSpacing: CGFloat = 8
    static let borderRadius: CGFloat = 6
    static let descriptionLines = 2
    static let sizeWidth: CGFloat = 62
    static let folderSeparator = " / "
    static let libraryWidth: CGFloat = 260
    static let rowHeight: CGFloat = 34
    static let skipsWidth: CGFloat = 378
    static let skipsHeight: CGFloat = 250

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
}

struct ImportPreview: View {
    let urls: [URL]
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var scan: ImportScan.Summary?
    @UIState private var scanError = ""
    @UIState private var selected = Set<URL>()
    @UIState private var libraryID: UUID?
    @UIState private var folderID: UUID?
    @UIState private var tagText = ""
    @UIState private var combined = false
    @UIState private var preserve = true
    @UIState private var showSkipped = false
    @UIState private var running = false
    @UIState private var failure = ""

    private var library: Library? {
        workspace.writable.first { $0.id == libraryID }?.library
    }

    private var preservesFolders: Bool { preserve && !combined }

    var body: some View {
        let files = scan?.files.filter { selected.contains($0.id) } ?? []
        let bytes = files.reduce(0) { $0 + $1.bytes }
        let issue = validation(files, bytes: bytes)
        VStack(alignment: .leading, spacing: ImportLayout.spacing) {
            header
            if let scan {
                destination(files)
                PreviewList(scan: scan, selection: $selected, showSkipped: $showSkipped)
                if !failure.isEmpty { warning(failure) }
                else if let issue, !files.isEmpty { warning(issue) }
                else { hint }
                if library?.hierarchical == true {
                    Text(LibraryLayoutPrompt.saveHint).font(.caption).foregroundStyle(Ink.secondary)
                } else if let note = AttachmentFormat.compatibilityNotice(for: files.map(\.id)) {
                    Text(note).font(.caption).foregroundStyle(Ink.secondary)
                } else if !combined && ((preservesFolders && scan.hasHierarchy) || !tagText.clean.isEmpty || folderID != nil) {
                    Text(Desktop.organizationNotice).font(.caption).foregroundStyle(Ink.secondary)
                }
            } else if !scanError.isEmpty {
                BlankState(symbol: "folder.badge.questionmark", title: "无法预览资料", detail: scanError)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: ImportLayout.spacing) {
                    ProgressView().controlSize(.small)
                    Text("正在检查文件格式和可提取的文字…").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Text("已选 \(files.count) 份 · \(ImportLayout.size(bytes))")
                    .monospacedDigit().foregroundStyle(Ink.secondary)
                Spacer()
                if running { ProgressView().controlSize(.small) }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(combined ? "继续编辑…" : "导入所选") { submit(files) }
                    .keyboardShortcut(.defaultAction).disabled(issue != nil || workspace.inProgress)
            }
        }
        .padding(ImportLayout.inset).frame(width: ImportLayout.width, height: ImportLayout.height)
        .disabled(running).interactiveDismissDisabled(running)
        .onChange(of: selected) { _, _ in failure = "" }
        .onChange(of: folderID) { _, _ in failure = "" }
        .onChange(of: tagText) { _, _ in failure = "" }
        .onChange(of: combined) { _, _ in failure = "" }
        .onChange(of: preserve) { _, _ in failure = "" }
        .task { await load() }
    }

    private var header: some View {
        HStack {
            Text("导入资料").font(.title2.weight(.semibold))
            Spacer()
            Picker("导入方式", selection: $combined) {
                Text("每份一篇").tag(false)
                Text("合并为专题").tag(true)
            }.labelsHidden().pickerStyle(.segmented).fixedSize().disabled(scan == nil)
        }
    }

    private func destination(_ files: [ImportScan.Candidate]) -> some View {
        VStack(alignment: .leading, spacing: ImportLayout.spacing) {
            if let library {
                HStack(spacing: ImportLayout.inset) {
                    Picker("知识库", selection: Binding(get: { library.id }, set: { next in
                        libraryID = next
                        folderID = nil
                        failure = ""
                    })) {
                        ForEach(workspace.writable) { shelf in
                            Text(shelf.displayName).lineLimit(1).tag(shelf.id)
                        }
                    }.frame(width: ImportLayout.libraryWidth)
                    FolderPicker(library: library, selection: $folderID)
                }
                HStack(spacing: ImportLayout.inset) {
                    TagField(text: $tagText)
                    if scan?.hasHierarchy == true {
                        Toggle("保留文件夹层级", isOn: Binding(get: { preservesFolders }, set: { preserve = $0 }))
                            .toggleStyle(.checkbox).disabled(combined).fixedSize()
                    }
                    if !files.isEmpty {
                        let paths = files.map(\.file.folders)
                        MCPDestinationNotice(library: library, folderID: folderID,
                                             placement: preservesFolders && scan?.hasHierarchy == true ? .imports(paths) : .document)
                    }
                }
            } else {
                warning("没有可写入的知识库。")
            }
        }
    }

    private var hint: some View {
        let message: String
        if combined { message = "最多合并 \(Policy.maxFiles) 份资料。将在保存后生成一篇专题。" }
        else if scan?.files.contains(where: { NoteImage.isImage($0.id.lastPathComponent) }) == true &&
                scan?.files.contains(where: { MarkdownImageBatch.isMarkdown($0.id) }) == true {
            message = ImagePaste.importHint
        } else if preservesFolders && scan?.hasHierarchy == true {
            message = "将在保存位置下保留所选文件夹及子目录，同一目录内的重复内容会跳过。"
        } else { message = "每份资料生成一篇文档，同一目录内的重复内容会跳过。" }
        return Text(message).font(.callout).foregroundStyle(Ink.secondary)
    }

    private func warning(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.red).lineLimit(ImportLayout.descriptionLines).help(text).textSelection(.enabled)
    }

    private func validation(_ files: [ImportScan.Candidate], bytes: Int) -> String? {
        guard !files.isEmpty else { return "请选择资料。" }
        guard let library else { return "没有可写入的知识库。" }
        if combined && files.count > Policy.maxFiles { return "一个专题最多合并 \(Policy.maxFiles) 份，请取消部分选择。" }
        if bytes > Policy.maxBatchBytes { return "本批资料超过 \(ImportLayout.size(Policy.maxBatchBytes))，请取消部分选择。" }
        if preservesFolders, let issue = ImportScan.hierarchyIssue(files, in: library, parent: folderID) { return issue }
        do { _ = try LibraryTags.parse(tagText) } catch { return error.localizedDescription }
        return nil
    }

    private func load() async {
        guard scan == nil else { return }
        guard let destination = workspace.commandDestination.creation else {
            scanError = CommandDestination.unavailable
            return
        }
        libraryID = destination.shelf.id
        folderID = destination.folderID
        let inputs = urls
        let job = Task.detached(priority: .userInitiated) { try ImportScan.scan(inputs) }
        do {
            let summary = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            try Task.checkCancellation()
            selected = Set(summary.files.map(\.id))
            scan = summary
        } catch {
            if !Task.isCancelled { scanError = error.localizedDescription }
        }
    }

    private func submit(_ files: [ImportScan.Candidate]) {
        guard !running, !workspace.inProgress, let libraryID, !files.isEmpty,
              validation(files, bytes: files.reduce(0) { $0 + $1.bytes }) == nil else { return }
        failure = ""
        do {
            let tags = try LibraryTags.parse(tagText)
            if combined {
                try workspace.combineImport(files: files.map(\.id), libraryID: libraryID, folderID: folderID, tags: tags)
            } else {
                let planned = files.map { preservesFolders ? $0.file : ImportFile(url: $0.id) }
                running = true
                Task {
                    defer { running = false }
                    do { try await workspace.importBatch(planned, libraryID: libraryID, folderID: folderID, tags: tags, collectPictures: true) }
                    catch { failure = error.localizedDescription }
                }
            }
        } catch { failure = error.localizedDescription }
    }
}

private struct PreviewList: View {
    let scan: ImportScan.Summary
    @Binding var selection: Set<URL>
    @Binding var showSkipped: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: ImportLayout.spacing) {
                let all = selection.count == scan.files.count
                Button(all ? "取消全选" : "全选") { selection = all ? [] : Set(scan.files.map(\.id)) }
                    .buttonStyle(.link).disabled(scan.files.isEmpty)
                Text("可导入 \(scan.files.count) 份").foregroundStyle(Ink.secondary)
                Spacer()
                if scan.skipped > 0 {
                    Button { showSkipped = true } label: {
                        Label("跳过 \(scan.skipped) 项", systemImage: "info.circle")
                    }.buttonStyle(.plain).foregroundStyle(Ink.accent).help("查看跳过原因")
                        .popover(isPresented: $showSkipped) { SkippedItems(scan: scan) }
                }
            }.font(.callout).padding(.horizontal, ImportLayout.spacing).frame(height: ImportLayout.rowHeight)
                .background(Ink.chrome)
            Divider()
            if scan.files.isEmpty {
                BlankState(symbol: "doc.text.magnifyingglass", title: "没有可导入的资料",
                           detail: AttachmentFormat.supported)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(scan.files) { item in row(item) }
                    }.padding(.horizontal, ImportLayout.spacing)
                }.frame(maxHeight: .infinity)
            }
        }.background(Ink.sheet).clipShape(RoundedRectangle(cornerRadius: ImportLayout.borderRadius))
            .overlay { RoundedRectangle(cornerRadius: ImportLayout.borderRadius).strokeBorder(Ink.edge) }
    }

    private func row(_ item: ImportScan.Candidate) -> some View {
        let file = item.file
        let symbol = AttachmentFormat.kind(ext: file.url.pathExtension).symbol
        let folder = file.folders.joined(separator: ImportLayout.folderSeparator)
        return Toggle(isOn: Binding(get: { selection.contains(item.id) }, set: { included in
            if included { selection.insert(item.id) } else { selection.remove(item.id) }
        })) {
            HStack(spacing: ImportLayout.compactSpacing) {
                Image(systemName: symbol).foregroundStyle(.secondary)
                Text(file.url.lastPathComponent).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Spacer(minLength: 0)
                Text(folder.isEmpty ? file.url.deletingLastPathComponent().lastPathComponent : folder)
                    .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                Text(ImportLayout.size(item.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize().frame(minWidth: ImportLayout.sizeWidth, alignment: .trailing)
            }.contentShape(Rectangle())
        }.toggleStyle(.checkbox).frame(height: ImportLayout.rowHeight).help(file.url.path)
    }
}

private struct SkippedItems: View {
    let scan: ImportScan.Summary
    var body: some View {
        VStack(alignment: .leading, spacing: ImportLayout.spacing) {
            Text("已跳过 \(scan.skipped) 项").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: ImportLayout.compactSpacing) {
                    ForEach(ImportScan.Skip.allCases, id: \.self) { kind in
                        if let count = scan.skips[kind] {
                            HStack {
                                Text(kind.rawValue)
                                Spacer()
                                Text("\(count)").monospacedDigit()
                            }
                        }
                    }
                    Divider()
                    ForEach(scan.examples.indices, id: \.self) { index in
                        Text(scan.examples[index]).lineLimit(ImportLayout.descriptionLines).help(scan.examples[index])
                    }
                    if scan.skipped > scan.examples.count { Text("仅显示前 \(scan.examples.count) 项明细。") }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: ImportLayout.skipsHeight)
            Text("已跳过的目录按一项计，未读取其内部文件。").font(.caption).foregroundStyle(.secondary)
        }.font(.callout).padding(ImportLayout.inset).frame(width: ImportLayout.skipsWidth)
    }
}
