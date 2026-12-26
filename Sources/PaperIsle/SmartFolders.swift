import SwiftUI
import IsleCore

enum IndexStatus: String {
    case working = "正在索引", ready = "本地索引", fallback = "内存检索"

    var notice: String? { self == .ready ? nil : rawValue }
}

struct FolderShortcut: Codable, Hashable, Sendable {
    let entry: EntryKey
    let folder: UUID
}

enum ModificationWindow: String, Codable, CaseIterable, Sendable {
    case any = "不限时间", recent = "近 7 天更新", stale = "90 天未维护"
    private static let week = 7, quarter = 90

    func includes(_ date: Date, now: Date) -> Bool {
        guard self != .any else { return true }
        let days = self == .recent ? Self.week : Self.quarter
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now) else { return false }
        return self == .recent ? date >= cutoff && date <= now : date < cutoff
    }
}

struct SmartRule: Codable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    var libraryID: UUID?
    var query = ""
    var tag = ""
    var kind = LibraryKind.all
    var window = ModificationWindow.any
    var field = ""
    var value = ""

    func validate() throws {
        guard !name.isEmpty else { throw Problem("请输入智能文件夹名称。") }
        let inputs = [(name, "名称", Policy.maxName), (query, "关键词", Policy.maxQuery), (tag, "标签", Policy.maxTagName),
                      (field, "属性名", Policy.maxAttributeName), (value, "属性值", Policy.maxAttributeValue)]
        for (text, label, limit) in inputs where !text.isEmpty {
            guard text.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size, try text.checked(label, limit: limit) == text
            else { throw Problem("请检查\(label)的长度和首尾空格。") }
        }
        if !tag.isEmpty { _ = try Organization.tags([tag]) }
        guard value.isEmpty || !field.isEmpty else { throw Problem("填写属性值时需指定属性名。") }
        guard libraryID != nil || !tag.isEmpty || !query.isEmpty || kind != .all || window != .any || !field.isEmpty
        else { throw Problem("请设置至少一项筛选条件。") }
    }

    func matches(_ entry: Entry, now: Date) -> Bool {
        includesMetadata(entry, now: now) && entry.doc.matches(query)
    }

    func includesMetadata(_ entry: Entry, now: Date) -> Bool {
        let doc = entry.doc
        guard libraryID == nil || entry.library.id == libraryID,
              window.includes(doc.modified, now: now), kind.accepts(doc),
              tag.isEmpty || doc.tags.contains(where: { Organization.key($0) == Organization.key(tag) }) else { return false }
        if !field.isEmpty {
            guard let property = doc.attributes.first(where: { Organization.key($0.key) == Organization.key(field) }),
                  value.isEmpty || property.value.localizedCaseInsensitiveContains(value) else { return false }
        }
        return true
    }

    var description: String {
        [kind == .all ? "" : kind.rawValue, window == .any ? "" : window.rawValue,
         query, tag.isEmpty ? "" : "#" + tag, field, value].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct SmartFolderSheet: View {
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: SmartRule
    @UIState private var issue = ""
    @UIState private var removing = false
    init(_ rule: SmartRule) { _draft = UIState(initialValue: rule) }
    private var exists: Bool { model.local.rules?.contains { $0.id == draft.id } == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(exists ? "编辑智能文件夹" : "新建智能文件夹").font(.title2.weight(.semibold))
            Text("同时满足下列条件的文档会自动出现。规则保存在本机，原文位置保持不变。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("名称", text: $draft.name)
                Picker("范围", selection: $draft.libraryID) {
                    Text("全部知识库").tag(nil as UUID?)
                    ForEach(model.shelves) { shelf in Text(shelf.displayName).tag(Optional(shelf.id)) }
                    if let id = draft.libraryID, !model.shelves.contains(where: { $0.id == id }) {
                        Text("原库未连接").tag(Optional(id))
                    }
                }
                Picker("更新", selection: $draft.window) {
                    ForEach(ModificationWindow.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("类型", selection: $draft.kind) {
                    ForEach(LibraryKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                TextField("关键词", text: $draft.query, prompt: Text("标题、正文、属性或资料"))
                TextField("标签", text: $draft.tag, prompt: Text("精确匹配一个标签"))
                LabeledContent("属性") {
                    TextField("属性名", text: $draft.field)
                    TextField("包含的文字", text: $draft.value)
                }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
            HStack {
                if exists {
                    Button("删除规则…", role: .destructive) { removing = true }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        draft.name = draft.name.clean
                        draft.query = draft.query.clean
                        draft.field = draft.field.clean
                        draft.tag = draft.tag.clean
                        draft.value = draft.value.clean
                        try model.saveRule(draft)
                    } catch { issue = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 456)
            .confirmationDialog("删除智能文件夹？原文档将保留。", isPresented: $removing, titleVisibility: .visible) {
                Button("删除规则", role: .destructive) {
                    model.update { $0.removeSmartRule(draft.id) }
                    guard !exists else { return }
                    if model.scope == .smart(draft.id) { model.setScope(.all) }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
    }
}

struct ShortcutSheet: View {
    let entry: Entry
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var selection: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("添加文档快捷方式").font(.title2.weight(.semibold))
            Text(entry.doc.title).lineLimit(1)
            FolderPicker(library: entry.library, selection: $selection)
            Text("请选择同库的其他文件夹。快捷方式始终打开原文，只在本机显示，不计入导出。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("添加") {
                    guard let selection, selection != entry.doc.folderID,
                          let index = model.indexes[entry.library.id], index.byID[selection] != nil else { return }
                    model.update { $0.shortcuts = ($0.shortcuts ?? []).union([.init(entry: entry.id, folder: selection)]) }
                    model.openFolder(.folder(entry.library.id, selection))
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(selection == nil || selection == entry.doc.folderID)
            }
        }.padding(22).frame(width: 420)
    }
}
