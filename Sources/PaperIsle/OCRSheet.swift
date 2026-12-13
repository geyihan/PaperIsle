import SwiftUI
import IsleCore

struct OCRFilter: Equatable, Sendable {
    let inventory: UUID?
    let generation: UUID
    let scope: OCRScope
    let category: OCRStatus
    let query: String
}

struct OCRRows: Sendable {
    let filter: OCRFilter
    private(set) var ids = [OCRItem.ID]()
    private(set) var pending = [OCRItem.ID]()
    private(set) var unique = [OCRItem.ID]()

    init(_ filter: OCRFilter, inventory: OCRInventory, index: OCRIndex, failures: Set<String>) throws {
        self.filter = filter
        guard inventory.id == filter.inventory else { throw OCRRules.stale }
        guard filter.query.utf8.count <= ReadingPolicy.maxQueryBytes, filter.query.count <= Policy.maxQuery,
              filter.query.rangeOfCharacter(from: .controlCharacters) == nil else { throw Problem(OCRRules.invalidQuery) }
        let term = filter.query.clean
        var seen = Set<String>()
        for item in inventory.contents(filter.scope) {
            try Task.checkCancellation()
            let status = OCRStatus.state(index[item.source], failed: failures.contains(item.digest))
            guard filter.category == .all || filter.category == status, item.matches(term) else { continue }
            ids.append(item.id)
            if seen.insert(item.digest).inserted {
                unique.append(item.id)
                if status == .pending || status == .failed { pending.append(item.id) }
            }
        }
    }
}

extension OCRStatus {
    static func state(_ record: OCRRecord?, failed: Bool) -> Self {
        if failed { return .failed }
        guard let record else { return .pending }
        return record.pages.isEmpty ? .empty : .ready
    }
}

private enum OCRConfirmation: String, Identifiable {
    case rebuild = "重新识别当前列表", remove = "移除本机识别记录", clear = "清空所有识别缓存"
    var id: String { rawValue }
    var message: String {
        switch self {
        case .rebuild: return "按原件内容去重后逐份处理。成功后替换本机结果，失败或取消保留原记录。"
        case .remove: return "所有引用相同原件的文档将不再显示这份识别文字。原件与正文保留。"
        case .clear: return "将移除所有知识库的本机识别缓存。原件与正文保留，可重新识别。"
        }
    }
}

struct OCRSheet: View {
    private typealias Layout = OCRLayout
    @ObservedObject var model: Workspace
    @ObservedObject private var service: OCRService
    @Environment(\.dismiss) private var dismiss
    let initial: OCRScope
    @UIState private var scope: OCRScope
    @UIState private var category = OCRStatus.all
    @UIState private var query = ""
    @UIState private var filtered: OCRRows?
    @UIState private var filterIssue: String?
    @UIState private var selection: OCRItem.ID?
    @UIState private var confirm: OCRConfirmation?

    init(model: Workspace, scope: OCRScope) {
        self.model = model
        self.service = model.recognition
        initial = scope
        _scope = UIState(initialValue: scope)
    }

    private var input: OCRFilter {
        OCRFilter(inventory: service.inventory?.id, generation: service.generation,
                  scope: scope, category: category, query: query)
    }

    private var rows: OCRRows? { filtered?.filter == input ? filtered : nil }
    private var item: OCRItem? {
        guard let selection, rows != nil else { return nil }
        return service.inventory?[selection]
    }
    private var busy: Bool { service.busy || model.inProgress }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            header
            Divider()
            HStack(spacing: Layout.margin) {
                sidebar.frame(width: Layout.sidebar)
                Divider()
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .padding(Layout.inset).frame(width: Layout.width, height: Layout.height)
        .interactiveDismissDisabled(service.progress != nil)
        .task(id: input) { [input] in await filter(input) }
        .confirmationDialog(confirm?.rawValue ?? Layout.title,
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { action in
            Button(action.rawValue, role: action == .rebuild ? nil : .destructive) { execute(action) }
            Button("取消", role: .cancel) {}
        } message: { action in Text(action.message) }
    }

    private var header: some View {
        HStack(spacing: Layout.gap) {
            Text(Layout.title).font(.title3.weight(.semibold)).fixedSize()
            Picker("范围", selection: $scope) {
                Text(OCRScope.all.label).tag(OCRScope.all)
                ForEach(model.shelves) { shelf in
                    Text("\(shelf.displayName) · \(shelf.id.uuidString.prefix(Layout.shortID))")
                        .tag(OCRScope.library(shelf.id))
                }
                switch initial {
                case .all, .library: EmptyView()
                default: Text(initial.label).tag(initial)
                }
            }.labelsHidden().lineLimit(1)
            Spacer(minLength: .zero)
            Button("识别待处理 \(rows?.pending.count ?? 0) 份") {
                if let rows, let version = rows.filter.inventory {
                    model.performRecognition { $0.recognize(rows.ids, version: version) }
                }
            }.fixedSize().disabled(rows?.pending.isEmpty != false).themedPrimary()
            Menu {
                Button("重新识别当前列表 \(rows?.unique.count ?? 0) 份…") { confirm = .rebuild }
                    .disabled(rows?.unique.isEmpty != false)
                Button("移除所选原件的识别记录…") { confirm = .remove }
                    .disabled(item.flatMap { service.index[$0.source] } == nil)
                Divider()
                Button("重新加载本机缓存") { model.performRecognition { $0.synchronize(model.shelves, reload: true) } }
                Button("清空所有识别缓存…") { confirm = .clear }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("重新识别与管理缓存")
        }.disabled(busy)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            TextField("查找文件名、文档或知识库", text: $query)
                .textFieldStyle(.roundedBorder)
                .onChange(of: query) { _, value in
                    if value.count > Policy.maxQuery { query = String(value.prefix(Policy.maxQuery)) }
                }
            HStack {
                Picker("状态", selection: $category) {
                    ForEach(OCRStatus.allCases, id: \.self) { key in Text(key.rawValue).tag(key) }
                }.labelsHidden().fixedSize()
                Spacer()
                Text("\(rows?.ids.count ?? 0) 条 · 去重后 \(rows?.unique.count ?? 0) 份")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            if let filterIssue {
                Text(filterIssue).foregroundStyle(Ink.accent)
                Spacer()
            } else if let rows {
                List(rows.ids, id: \.self, selection: $selection) { key in
                    if let candidate = service.inventory?[key] {
                        row(candidate).tag(key)
                    }
                }.listStyle(.plain)
            } else { Spacer() }
        }.disabled(busy)
    }

    private func row(_ item: OCRItem) -> some View {
        let state = service.status(item)
        let subtitle = [item.entry.libraryName, item.entry.doc.title].joined(separator: Layout.separator)
        return VStack(alignment: .leading, spacing: Layout.small) {
            HStack(spacing: Layout.small) {
                Image(systemName: item.source.attachmentKind.symbol)
                Text(verbatim: item.source.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: .zero)
                Text(service.progress?.item == item.id ? "处理中" : state.rawValue)
                    .font(.caption).fixedSize()
            }
            Text(verbatim: subtitle).font(.callout).lineLimit(1).foregroundStyle(.secondary)
        }.frame(height: Layout.rowHeight).contentShape(Rectangle())
            .help([item.source.name, subtitle].joined(separator: ReadingPolicy.separator))
    }

    @ViewBuilder private var detail: some View {
        if let item {
            VStack(alignment: .leading, spacing: Layout.gap) {
                HStack {
                    Text(verbatim: item.source.name).font(.headline).lineLimit(1).truncationMode(.middle).help(item.source.name)
                    Spacer()
                    Button(service.index[item.source] == nil ? "识别此件" : "重新识别") {
                        if let version = rows?.filter.inventory {
                            model.performRecognition { $0.recognize([item.id], version: version, rebuild: true) }
                        }
                    }.disabled(busy)
                    Button("打开文档") {
                        model.panel = nil
                        model.navigate(item.entry.id)
                    }.disabled(busy)
                }
                let references = service.inventory?.counts[item.digest] ?? .zero
                Text("\(item.entry.doc.title) · 共 \(references) 处引用 · \(item.digest.prefix(Layout.shortID))")
                    .lineLimit(1).truncationMode(.middle).font(.callout).foregroundStyle(Ink.secondary)
                if let failure = service.failures[item.digest] {
                    Text(verbatim: failure).help(failure).foregroundStyle(Ink.accent).lineLimit(Layout.rowLimit)
                    if service.index[item.source] != nil { Text("以下为上次成功的识别结果。").font(.callout) }
                }
                Divider()
                if let record = service.index[item.source] {
                    if record.pages.isEmpty {
                        BlankState(symbol: Layout.symbol, title: "未检出新的文字",
                                   detail: record.kind == .pdf ? OCRRules.emptyPDF : OCRRules.emptyImage)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        OCRInspector(item: item, record: record).id(item.id).id(service.generation)
                    }
                } else {
                    BlankState(symbol: Layout.symbol, title: "按需识别图片和扫描件",
                               detail: "原件在这台 Mac 上处理，PDF 会跳过已有文字层的页面。\n识别后可在全文搜索中查找，点击结果核对原页。")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        } else if service.loading || (rows == nil && filterIssue == nil && service.issue == nil) {
            ProgressView().controlSize(.small)
        } else {
            BlankState(symbol: Layout.symbol, title: "没有符合条件的原件",
                       detail: "可切换范围或状态。导入图片和 PDF 后，原件会显示在这里。")
        }
    }

    @ViewBuilder private var footer: some View {
        if let progress = service.progress {
            HStack {
                VStack(alignment: .leading, spacing: Layout.small) {
                    let name = service.inventory?[progress.item]?.source.name ?? ""
                    let pages = progress.pages > 0 ? " · \(progress.page) / \(progress.pages) 页" : ""
                    Text("\(progress.completed + 1) / \(progress.total) 份\(pages) · \(name)")
                        .lineLimit(1).truncationMode(.middle)
                    Text(service.cancelling ? "正在停止，保留已完成的原件。" : "首次识别需要准备模型，取消在当前页结束后生效。")
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
                Spacer()
                let fraction = progress.pages > 0 ? Double(progress.page) / Double(progress.pages) : .zero
                ProgressView(value: Double(progress.completed) + fraction, total: Double(progress.total))
                    .frame(width: Layout.searchWidth)
                Button("取消识别") { service.cancel() }.disabled(service.cancelling)
            }
        } else {
            HStack {
                VStack(alignment: .leading, spacing: Layout.small) {
                    if let problem = service.issue {
                        Text(verbatim: problem).foregroundStyle(Ink.accent).lineLimit(1).help(problem)
                    } else if let message = service.message {
                        Text(verbatim: message).lineLimit(1).help(message)
                    }
                    Text("本机明文缓存 · 不改动原件，不随知识库备份或分享。识别可能有误，以原页为准。")
                        .foregroundStyle(Ink.secondary).font(.callout)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private func execute(_ action: OCRConfirmation) {
        guard !busy else { return }
        if action == .clear { model.performRecognition { $0.clear() }; return }
        guard let rows, let version = rows.filter.inventory else { return }
        switch action {
        case .remove:
            if let item { model.performRecognition { $0.remove([item.id], version: version) } }
        case .rebuild: model.performRecognition { $0.recognize(rows.ids, version: version, rebuild: true) }
        case .clear: break
        }
    }

    private func filter(_ request: OCRFilter) async {
        guard !Task.isCancelled else { return }
        filterIssue = nil
        guard let inventory = service.inventory else { return }
        let index = service.index, failures = Set(service.failures.keys)
        let job = Task.detached(priority: .userInitiated) {
            try OCRRows(request, inventory: inventory, index: index, failures: failures)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, input == request else { return }
            filtered = result
            if selection.map(result.ids.contains) != true { selection = result.ids.first }
        } catch {
            if !Task.isCancelled && input == request { filterIssue = error.localizedDescription }
        }
    }
}
