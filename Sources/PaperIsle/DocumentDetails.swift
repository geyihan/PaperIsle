import SwiftUI
import IsleCore

enum DocumentField: String, CaseIterable {
    case type = "类型", project = "项目", status = "状态", author = "作者", version = "版本"
}

struct AttributeDraft: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var name: String
    var value: String

    init(id: UUID = UUID(), name: String, value: String) {
        self.id = id
        self.name = name
        self.value = value
    }

    static func rows(_ fields: [String: String]) -> [Self] {
        let preferred = DocumentField.allCases.map(\.rawValue)
        let others = fields.keys.filter { !preferred.contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return (preferred + others).compactMap { name in
            fields[name].map { Self(name: name, value: $0) }
        }
    }

    static func fields(_ rows: [Self]) throws -> [String: String] {
        guard rows.count <= Policy.maxAttributes else {
            throw Problem("最多可添加 \(Policy.maxAttributes) 个属性。")
        }
        var fields = [String: String]()
        for row in rows {
            guard row.name.utf8.count <= Policy.maxAttributeName * MemoryLayout<Unicode.Scalar>.size,
                  row.value.utf8.count <= Policy.maxAttributeValue * MemoryLayout<Unicode.Scalar>.size else {
                throw Problem("属性名称或属性值的字节数超限。")
            }
            guard fields.updateValue(row.value, forKey: row.name) == nil else { throw Problem("属性名称重复。") }
        }
        // Reuse the on-disk validation for case folding, Unicode, whitespace and control characters.
        try Details.validateAttributes(fields)
        return fields
    }

    static func issue(_ rows: [Self]) -> String? {
        do { _ = try fields(rows); return nil }
        catch { return error.localizedDescription }
    }

    static func changed(_ rows: [Self], from original: [String: String]) -> Bool {
        guard let current = try? fields(rows) else { return true }
        return current != original
    }
}

enum DocumentTemplate: String, CaseIterable {
    case incident = "故障案例", delivery = "项目交付", meeting = "会议纪要", procedure = "操作手册"

    var sections: [String] {
        switch self {
        case .incident: return ["现象与影响", "排查过程", "根因", "恢复与验证", "预防措施"]
        case .delivery: return ["交付范围", "环境与版本", "实施记录", "验收结果", "遗留事项与负责人"]
        case .meeting: return ["时间与参会人", "议题", "结论", "行动项、负责人和期限"]
        case .procedure: return ["适用范围", "前置条件", "操作步骤", "结果核对", "异常与回退"]
        }
    }

    var body: String {
        sections.map { "## " + $0 }.joined(separator: DocumentAddition.paragraph)
    }
}

enum DocumentAddition {
    case template(DocumentTemplate)
    case personal(TemplatePattern)
    case reuse(UUID)
    case link(UUID)

    static let paragraph = "\n\n"
    static let opening = "[["
    private static let closing = "]]"
    private static let invalid = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)

    static func linkIssue(_ doc: Document, from original: Document, counts: [String: Int]) -> String? {
        guard doc.id != original.id else { return "不能关联自身" }
        guard counts[Organization.key(doc.title)] == 1 else { return "本库存在同名文档" }
        if let bound = original.references[doc.title], bound != doc.id { return "此标题已绑定其他文档" }
        let markup = opening + doc.title + closing
        guard let span = WikiLinks.spans(in: markup).first, span.label == doc.title,
              span.range == NSRange(location: 0, length: markup.utf16.count) else { return "标题无法作为文档链接" }
        return nil
    }

    static func titleCounts(in library: Library, excluding current: UUID) -> [String: Int] {
        var counts = [String: Int]()
        for doc in library.documents where doc.id != current { counts[Organization.key(doc.title), default: 0] += 1 }
        return counts
    }

    func appending(to text: String, from original: Document, in library: Library) throws -> String {
        func other(_ id: UUID) throws -> Document {
            guard id != original.id, let doc = library.documents.first(where: { $0.id == id }) else {
                throw Problem("请选择当前知识库中的其他文档。")
            }
            return doc
        }
        let extra: String
        switch self {
        case .template(let template): extra = template.body
        case .personal(let pattern): extra = try pattern.expanded().body
        case .reuse(let id): extra = try other(id).body
        case .link(let id):
            let target = try other(id)
            let counts = Self.titleCounts(in: library, excluding: original.id)
            if let issue = Self.linkIssue(target, from: original, counts: counts) { throw Problem(issue) }
            extra = Self.opening + target.title + Self.closing
        }
        return try Self.join(text, extra)
    }

    static func join(_ text: String, _ extra: String) throws -> String {
        let separator = text.isEmpty || text.hasSuffix(Self.paragraph) ? "" : Self.paragraph
        guard text.utf8.count <= Policy.maxRecord, extra.utf8.count <= Policy.maxRecord,
              text.utf8.count + separator.utf8.count + extra.utf8.count <= Policy.maxRecord else {
            throw Problem("追加后正文超过存储上限。")
        }
        guard !extra.clean.isEmpty else { throw Problem("这篇文档没有可复用的正文。") }
        let result = text + separator + extra
        guard result.count <= Policy.maxNote, result.rangeOfCharacter(from: Self.invalid) == nil else {
            throw Problem("追加后正文超过 \(Policy.maxNote) 个字符，或包含非法控制字符。")
        }
        return result
    }
}

private enum DetailLayout {
    static let width: CGFloat = 426
    static let listHeight: CGFloat = 210
    static let fieldWidth: CGFloat = 112
    static let edge: CGFloat = 16
    static let gap: CGFloat = 10
    static let rowPadding: CGFloat = 5
    static let maxQueryBytes = Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size
}

private enum DocumentTool: String, Identifiable {
    case attributes = "属性", template = "模板", link = "链接"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .attributes: return "list.bullet.rectangle"
        case .template: return "doc.on.doc"
        case .link: return "link"
        }
    }
}

struct EditorDetailsBar: View {
    let library: Library
    let original: Document
    @Binding var rows: [AttributeDraft]
    let append: (DocumentAddition) throws -> Void
    @UIState private var tool: DocumentTool?

    var body: some View {
        HStack(spacing: DetailLayout.gap) {
            button(.attributes, title: rows.isEmpty ? nil : "属性 \(rows.count)")
            button(.template)
            button(.link)
        }
        .buttonStyle(.plain).font(.callout)
        .popover(item: $tool) { active in
            if active == .attributes {
                AttributeEditor(rows: $rows) { tool = nil }
            } else {
                AdditionPicker(library: library, original: original, linking: active == .link) { choice in
                    try append(choice)
                    tool = nil
                }
            }
        }
    }

    private func button(_ item: DocumentTool, title: String? = nil) -> some View {
        Button { tool = item } label: {
            Label(title ?? item.rawValue, systemImage: item.symbol).fixedSize().navigationTarget()
        }
        .help(item == .link ? "追加库内文档链接，也可手写 [[标题]]" : item.rawValue)
    }
}

struct AttributeEditor: View {
    @Binding var rows: [AttributeDraft]
    let close: () -> Void
    private enum Focus: Hashable { case name(UUID), value(UUID) }
    @FocusState private var editing: Focus?

    var body: some View {
        let issue = AttributeDraft.issue(rows)
        VStack(alignment: .leading, spacing: DetailLayout.gap) {
            HStack {
                Text("文档属性").font(.headline)
                Spacer()
                Text("\(rows.count) / \(Policy.maxAttributes)").foregroundStyle(.secondary).monospacedDigit()
                Button("完成", action: close).disabled(issue != nil)
            }
            Text("名称最多 \(Policy.maxAttributeName) 字，值最多 \(Policy.maxAttributeValue) 字。保存后属性会随文档分享。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: DetailLayout.gap) {
                        ForEach($rows) { $row in
                            let id = row.id
                            HStack {
                                TextField("属性名称", text: $row.name)
                                    .focused($editing, equals: .name(id)).frame(width: DetailLayout.fieldWidth)
                                TextField("属性值", text: $row.value)
                                    .focused($editing, equals: .value(id))
                                Button { rows.removeAll { $0.id == id } } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                }.buttonStyle(.plain).help("删除属性")
                            }.id(id)
                        }
                    }
                }
                .frame(height: rows.isEmpty ? 0 : DetailLayout.listHeight)
                .onChange(of: rows.count) { old, new in
                    guard new > old, let row = rows.last else { return }
                    proxy.scrollTo(row.id, anchor: .bottom)
                    editing = row.name.isEmpty ? .name(row.id) : .value(row.id)
                }
            }
            if let issue { Text(issue).foregroundStyle(.red).font(.callout) }
            HStack {
                ForEach(DocumentField.allCases, id: \.self) { preset in
                    Button(preset.rawValue) { add(preset.rawValue) }
                        .disabled(rows.contains { Organization.key($0.name) == Organization.key(preset.rawValue) })
                }
                Spacer()
                Button { add("") } label: { Label("自定义", systemImage: "plus") }
            }.controlSize(.small).disabled(rows.count >= Policy.maxAttributes)
        }.padding(DetailLayout.edge).frame(width: DetailLayout.width)
    }

    private func add(_ name: String) {
        guard rows.count < Policy.maxAttributes else { return }
        rows.append(.init(name: name, value: ""))
    }
}

private struct AdditionPicker: View {
    let library: Library
    let original: Document
    let linking: Bool
    let insert: (DocumentAddition) throws -> Void
    private enum Origin: String, CaseIterable {
        case preset = "内置模板", personal = "我的模板", reuse = "本库笔记"

        var hint: String {
            switch self {
            case .preset: return "点击将模板追加到末尾，保留已有内容。"
            case .personal: return "追加正文、补充标签和属性，仅填写空标题。已有同名属性保持原值。"
            case .reuse: return "仅把所选笔记正文追加到末尾，不复制属性、标签和原件。"
            }
        }
    }
    @UIState private var origin = Origin.preset
    @UIState private var query = ""
    @UIState private var issue = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DetailLayout.gap) {
            if linking {
                Text("关联库内文档").font(.headline)
                Text("点击追加到末尾，也可在代码块外手写 [[标题]]。保存时仅关联本库中唯一匹配的其他文档。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Picker("模板来源", selection: $origin) {
                    ForEach(Origin.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.navigationSegments()
                Text(origin.hint)
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if linking || origin == .reuse { documents }
            else if origin == .personal {
                PersonalTemplatePicker { choose(.personal($0)) }
            } else { templates }
            if !issue.isEmpty {
                Text(issue).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(DetailLayout.edge).frame(width: DetailLayout.width)
            .onChange(of: origin) { _, _ in issue = "" }
    }

    private var templates: some View {
        ForEach(DocumentTemplate.allCases, id: \.self) { template in
            Button { choose(.template(template)) } label: {
                option(template.rawValue, detail: template.sections.joined(separator: " · "))
            }.buttonStyle(.plain)
        }
    }

    private var documents: some View {
        let term = query.clean
        let counts = DocumentAddition.titleCounts(in: library, excluding: original.id)
        let matches = library.documents.filter {
            $0.id != original.id && (linking || !$0.body.clean.isEmpty) &&
            (term.isEmpty || $0.title.localizedCaseInsensitiveContains(term))
        }
        return VStack(alignment: .leading, spacing: DetailLayout.gap) {
            TextField("查找文档标题", text: $query)
                .onChange(of: query) { _, value in
                    if value.count > Policy.maxQuery { query = String(value.prefix(Policy.maxQuery)) }
                    if query.utf8.count > DetailLayout.maxQueryBytes { query = "" }
                }
            if matches.isEmpty {
                Text(term.isEmpty ? "本库没有其他可用文档。" : "没有匹配的文档。").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DetailLayout.rowPadding) {
                        ForEach(matches) { doc in
                            let problem = linking ? DocumentAddition.linkIssue(doc, from: original, counts: counts) : nil
                            Button { choose(linking ? .link(doc.id) : .reuse(doc.id)) } label: {
                                option(doc.title, detail: problem ?? subtitle(doc))
                            }.buttonStyle(.plain).disabled(problem != nil)
                        }
                    }
                }.frame(height: DetailLayout.listHeight)
            }
        }
    }

    private func subtitle(_ doc: Document) -> String {
        let folder = doc.folderID.flatMap { id in library.folders.first { $0.id == id }?.name }
        let text = String(doc.body.prefix(Desktop.summaryLength)).replacingOccurrences(of: "\n", with: " ").clean
        return [folder, text.isEmpty ? doc.sources.first?.name : text].compactMap { $0 }.joined(separator: " · ")
    }

    private func option(_ name: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: DetailLayout.rowPadding) {
            Text(name).font(.body.weight(.medium)).lineLimit(1)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }.padding(.vertical, DetailLayout.rowPadding)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func choose(_ addition: DocumentAddition) {
        do { try insert(addition) }
        catch { issue = error.localizedDescription }
    }
}
