import SwiftUI
import IsleCore

private enum TemplateLayout {
    static let width: CGFloat = 734
    static let height: CGFloat = 482
    static let sidebar: CGFloat = 212
    static let editorPickerHeight: CGFloat = 202
    static let inset: CGFloat = 20
    static let gap: CGFloat = 12
    static let small: CGFloat = 6
    static let rowHeight: CGFloat = 30
    static let lineSpacing: CGFloat = 4
    static let corner: CGFloat = 6
    static let separator = " · "
    static let notice = "模板以明文保存在本机。用模板生成的文档会随知识库分享。"
    static let copied = "已带入正文、标签与属性。原件和链接绑定不会复制，保存前请核对敏感内容。"
}

private struct TemplateEdit {
    let replacing: UUID?
    let pattern: TemplatePattern
    var copiedDocument = false
}

extension Workspace {
    var templateDestination: Shelf? {
        active.flatMap { $0.mode.writable ? $0 : nil } ?? writable.first
    }

    /// Match the regular new-document destination, including an active folder and tag.
    func newDocument(template: TemplatePattern) throws {
        guard case .templates = panel, !inProgress, !editingTemplate else { throw Problem("请先结束当前操作。") }
        guard let target = templateDestination else {
            throw Problem("没有可写入的知识库。")
        }
        let folder = target.id == scope.libraryID ? currentFolderID : nil
        if let folder, indexes[target.id]?.byID[folder] == nil { throw Problem("当前文件夹暂不可用。") }
        let original = Document(title: "", body: "", folderID: folder, tags: filters.tag.map { [$0] } ?? [])
        let doc = try template.applying(to: original)
        panel = .edit(target.library, doc, [])
    }
}

struct TemplateCenter: View {
    @ObservedObject var model: Workspace
    let source: Entry?
    @Environment(\.dismiss) private var dismiss
    @UIState private var store: TemplateStore?
    @UIState private var preferred = TemplateChoice.preset(.incident)
    @UIState private var editing: TemplateEdit?
    @UIState private var removing: PersonalTemplate?
    @UIState private var issue = ""
    @UIState private var loaded = false
    @UIState private var query = ""

    var body: some View {
        Group {
            if let editing {
                TemplateForm(input: editing, issue: $issue,
                             cancel: { endEditing() }, save: { save($0, replacing: editing.replacing) })
            } else if !loaded {
                ProgressView().controlSize(.small)
            } else {
                browser
            }
        }
        .frame(width: TemplateLayout.width, height: TemplateLayout.height)
        .disabled(model.inProgress)
        .interactiveDismissDisabled(editing != nil || model.inProgress)
        .task {
            guard !loaded else { return }
            do {
                let snapshot = try await Task.detached { try TemplateStore.load() }.value
                guard !Task.isCancelled else { return }
                store = snapshot
                if let source {
                    begin(TemplateEdit(replacing: nil, pattern: .copying(source.doc), copiedDocument: true))
                }
            } catch { issue = error.localizedDescription }
            loaded = true
        }
        .onDisappear { model.editingTemplate = false }
        .confirmationDialog("删除本机模板「\(removing?.pattern.name ?? "")」？",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { item in
            Button("删除模板", role: .destructive) { remove(item) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("已创建的文档会保留。删除的模板无法从文档回收站恢复。") }
    }

    private var browser: some View {
        let results = TemplateCatalogue(query: query, items: store?.items ?? [], preferred: preferred)
        let destination = model.templateDestination
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("模板中心").font(.title2.weight(.semibold))
                Spacer()
                Button {
                    begin(.init(replacing: nil, pattern: .init(name: "", body: "")))
                } label: { Label("新建模板", systemImage: "plus") }.disabled(store == nil)
            }.padding(TemplateLayout.inset)
            Divider()
            HStack(spacing: 0) {
                choices(results).frame(width: TemplateLayout.sidebar).background(Ink.sidebar)
                Divider()
                if let selected = results.selected {
                    VStack(alignment: .leading, spacing: TemplateLayout.gap) {
                        actions(selected, choice: results.choice)
                        Divider()
                        TemplatePreview(pattern: selected).id(results.choice)
                    }.padding(TemplateLayout.inset)
                } else {
                    Text(results.valid ? "没有匹配的模板" : "查找内容不能包含控制字符或超过 \(Policy.maxQuery) 个字符。")
                        .foregroundStyle(Ink.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack(spacing: TemplateLayout.gap) {
                if model.inProgress { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: TemplateLayout.small) {
                    Text(destination.map { "新建到「\($0.displayName)」，可在编辑器更改位置。" } ?? "当前没有可写入的知识库。")
                        .lineLimit(1).truncationMode(.middle).help(destination?.displayName ?? "")
                    Text(issue.isEmpty ? TemplateLayout.notice : issue)
                        .font(.callout).foregroundStyle(issue.isEmpty ? Ink.secondary : Ink.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("用模板新建文档") {
                    guard let selected = results.selected else { return }
                    do { try model.newDocument(template: selected) }
                    catch { issue = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(results.selected == nil || destination == nil)
            }.padding(TemplateLayout.inset)
        }
    }

    private func choices(_ results: TemplateCatalogue) -> some View {
        let presets = results.presets, local = results.local
        let unfiltered = results.valid && query.clean.isEmpty
        return VStack(alignment: .leading, spacing: TemplateLayout.gap) {
            TextField("查找模板名称", text: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: TemplateLayout.small) {
                    if !presets.isEmpty {
                        Text("内置模板").font(.callout.weight(.medium)).foregroundStyle(Ink.secondary)
                        ForEach(presets, id: \.self) { preset in
                            row(preset.rawValue, .preset(preset), selected: results.choice)
                        }
                    }
                    if !local.isEmpty || unfiltered {
                        Text("我的模板").font(.callout.weight(.medium)).foregroundStyle(Ink.secondary)
                            .padding(.top, TemplateLayout.gap)
                        ForEach(local) { item in row(item.pattern.name, .personal(item.id), selected: results.choice) }
                    }
                    if local.isEmpty, unfiltered {
                        Text(store == nil ? "本机模板暂不可用" : "暂无自定义模板")
                            .foregroundStyle(Ink.secondary).font(.callout)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(TemplateLayout.gap)
    }

    private func row(_ name: String, _ value: TemplateChoice, selected choice: TemplateChoice?) -> some View {
        Button {
            preferred = value
            if store != nil { issue = "" }
        } label: {
            Text(name).lineLimit(1).foregroundStyle(choice == value ? Ink.accent : Ink.primary)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: TemplateLayout.rowHeight)
                .padding(.horizontal, TemplateLayout.small)
                .background(choice == value ? Ink.selected : Color.clear,
                            in: RoundedRectangle(cornerRadius: TemplateLayout.corner))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(name).accessibilityAddTraits(choice == value ? .isSelected : [])
    }

    private func actions(_ pattern: TemplatePattern, choice: TemplateChoice?) -> some View {
        HStack {
            Text(pattern.name).lineLimit(1).font(.headline).help(pattern.name)
            Spacer()
            if case .personal(let id) = choice {
                Button("编辑") { begin(.init(replacing: id, pattern: pattern)) }
                Button("删除…", role: .destructive) { removing = store?.items.first { $0.id == id } }
            }
            Button("复制为新模板") {
                var copy = pattern
                copy.name = ""
                begin(.init(replacing: nil, pattern: copy))
            }.disabled(store == nil)
        }
    }

    private func begin(_ input: TemplateEdit) {
        issue = ""
        model.editingTemplate = true
        editing = input
    }

    private func endEditing() {
        editing = nil
        issue = ""
        model.editingTemplate = false
    }

    private func save(_ pattern: TemplatePattern, replacing id: UUID?) {
        commit { try $0.saving(pattern, replacing: id) }
    }

    private func remove(_ item: PersonalTemplate) {
        commit { try $0.removing(item.id) }
    }

    private func commit(_ change: @escaping @Sendable (TemplateStore) throws -> TemplateStore) {
        guard let store, !model.inProgress else { return }
        model.inProgress = true
        Task {
            defer { model.inProgress = false }
            do {
                let updated = try await Task.detached { try change(store) }.value
                self.store = updated
                query = ""
                preferred = updated.items.first.map { .personal($0.id) } ?? .preset(.incident)
                endEditing()
            } catch { issue = error.localizedDescription }
        }
    }
}

private struct TemplatePreview: View {
    let pattern: TemplatePattern

    var body: some View {
        let value = (try? pattern.expanded()) ?? pattern
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TemplateLayout.gap) {
                if !value.title.isEmpty { Text(value.title).font(.title3.weight(.semibold)) }
                if !value.tags.isEmpty {
                    Text(value.tags.map { "#" + $0 }.joined(separator: TemplateLayout.separator)).foregroundStyle(Ink.accent)
                }
                if !value.attributes.isEmpty {
                    ForEach(AttributeDraft.rows(value.attributes), id: \.name) { row in
                        LabeledContent(row.name, value: row.value)
                    }
                }
                ForEach(Paragraph.parse(value.body)) { block in
                    Text(block.styled)
                        .font(block.role == .heading ? .headline : block.role == .code ? .body.monospaced() : .body)
                        .lineSpacing(TemplateLayout.lineSpacing)
                }
            }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct TemplateForm: View {
    let input: TemplateEdit
    @Binding var issue: String
    let cancel: () -> Void
    let save: (TemplatePattern) -> Void
    @UIState private var name: String
    @UIState private var title: String
    @UIState private var bodyText: String
    @UIState private var tags: String
    @UIState private var attributes: [AttributeDraft]
    @UIState private var showFields = false
    @UIState private var preview = false
    @UIState private var discard = false
    @FocusState private var naming: Bool

    init(input: TemplateEdit, issue: Binding<String>, cancel: @escaping () -> Void, save: @escaping (TemplatePattern) -> Void) {
        self.input = input
        _issue = issue
        self.cancel = cancel
        self.save = save
        _name = UIState(initialValue: input.pattern.name)
        _title = UIState(initialValue: input.pattern.title)
        _bodyText = UIState(initialValue: input.pattern.body)
        _tags = UIState(initialValue: input.pattern.tags.joined(separator: LibraryTags.separator))
        _attributes = UIState(initialValue: AttributeDraft.rows(input.pattern.attributes))
    }

    private var changed: Bool {
        let original = input.pattern
        return original.name != name || original.title != title || original.body != bodyText ||
            original.tags.joined(separator: LibraryTags.separator) != tags ||
            AttributeDraft.changed(attributes, from: original.attributes)
    }

    private func validated() throws -> TemplatePattern {
        let pattern = TemplatePattern(name: name, title: title, body: bodyText,
                                      tags: try LibraryTags.parse(tags), attributes: try AttributeDraft.fields(attributes))
        _ = try pattern.expanded()
        return pattern
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TemplateLayout.gap) {
            HStack {
                Text(input.replacing == nil ? "新建本机模板" : "编辑本机模板").font(.title2.weight(.semibold))
                Spacer()
                Picker("视图", selection: $preview) {
                    Text("编辑").tag(false)
                    Text("预览").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            Text(input.copiedDocument ? TemplateLayout.copied : TemplateLayout.notice)
                .font(.callout).foregroundStyle(Ink.secondary)
            if preview {
                Divider()
                if let pattern = try? validated() {
                    TemplatePreview(pattern: pattern)
                } else {
                    Text("填写有效的模板名称、正文和属性后可预览。").foregroundStyle(Ink.secondary)
                    Spacer()
                }
            } else {
                HStack {
                    TextField("模板名称", text: $name).focused($naming)
                    TextField("新文档标题（可选）", text: $title)
                }
                HStack {
                    TagField(text: $tags)
                    Button(attributes.isEmpty ? "属性" : "属性 \(attributes.count)") { showFields = true }
                        .popover(isPresented: $showFields) {
                            AttributeEditor(rows: $attributes) { showFields = false }
                        }
                }
                HStack {
                    Text("标题和正文支持 \(TemplatePolicy.date) 与 \(TemplatePolicy.time)，套用时按本机时间填入。")
                    Spacer()
                    Text("\(bodyText.count) / \(Policy.maxNote)").monospacedDigit()
                }.font(.caption).foregroundStyle(Ink.secondary)
                TextEditor(text: $bodyText).font(.body).lineSpacing(TemplateLayout.lineSpacing)
                    .overlay(alignment: .topLeading) {
                        if bodyText.isEmpty {
                            Text("模板正文，支持 Markdown").foregroundStyle(Ink.secondary)
                                .padding(TemplateLayout.small).allowsHitTesting(false)
                        }
                    }
                    .accessibilityLabel("模板正文")
            }
            if let message = AttributeDraft.issue(attributes) ?? (issue.isEmpty ? nil : issue) {
                Text(message).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Spacer()
                Button("取消") { changed ? (discard = true) : cancel() }.keyboardShortcut(.cancelAction)
                Button("保存模板") {
                    do { save(try validated()) }
                    catch { issue = error.localizedDescription; preview = false }
                }.keyboardShortcut("s").themedPrimary()
            }
        }.padding(TemplateLayout.inset)
            .onAppear { naming = true }
            .confirmationDialog("放弃本次模板修改？", isPresented: $discard, titleVisibility: .visible) {
                Button("放弃修改", role: .destructive) { cancel() }
                Button("继续编辑", role: .cancel) {}
            }
    }
}

struct PersonalTemplatePicker: View {
    let choose: (TemplatePattern) -> Void
    @UIState private var templates: [PersonalTemplate]?
    @UIState private var issue: String?

    var body: some View {
        Group {
            if let issue {
                Text(issue).foregroundStyle(Ink.accent)
            } else if let templates {
                if templates.isEmpty {
                    Text("暂无本机模板。可在“模板中心”新建，或将文档另存为模板。")
                        .font(.callout).foregroundStyle(Ink.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: TemplateLayout.small) {
                            ForEach(templates) { item in
                                let sample = String(item.pattern.body.prefix(Desktop.summaryLength))
                                Button { choose(item.pattern) } label: {
                                    VStack(alignment: .leading, spacing: TemplateLayout.small) {
                                        Text(item.pattern.name).lineLimit(1).font(.body.weight(.medium))
                                        Text(sample).font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                                    }.padding(.vertical, TemplateLayout.small)
                                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }.frame(height: TemplateLayout.editorPickerHeight)
                }
            } else { ProgressView().controlSize(.small) }
        }
        .task {
            do { templates = try await Task.detached { try TemplateStore.load().items }.value }
            catch { issue = error.localizedDescription }
        }
    }
}
