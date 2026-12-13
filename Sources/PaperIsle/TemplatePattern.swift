import Foundation
import IsleCore

enum TemplatePolicy {
    static let file = "templates.json"
    static let schema = 1
    static let maxItems = 100
    static let maxBytes = 4 * Policy.mebibyte
    static let maxNameBytes = Policy.maxName * MemoryLayout<Unicode.Scalar>.size
    static let maxQueryBytes = Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size
    static let date = "{{日期}}"
    static let time = "{{时间}}"
    static let dateFormat = "yyyy-MM-dd"
    static let timeFormat = "HH:mm"
    static let locale = Locale(identifier: "en_US_POSIX")
    static let invalid = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
    static let unavailable = Problem("模板文件无法安全读取。已保留原文件，本机模板暂停写入。")
    static let stale = Problem("本机模板已变化。当前操作未覆盖文件，请关闭并重新打开模板中心。")
    static let full = Problem("本机模板最多 \(maxItems) 份，文件不能超过 \(maxBytes / Policy.mebibyte) MiB。")
    static let duplicate = Problem("模板名称已使用，请更换名称。")
}

/// Only fields intended for reuse cross the boundary from a document to a template.
struct TemplatePattern: Equatable, Codable, Sendable {
    var name: String
    var title = ""
    var body: String
    var tags = [String]()
    var attributes = [String: String]()

    static func preset(_ value: DocumentTemplate) -> Self {
        Self(name: value.rawValue, title: value.rawValue + " " + TemplatePolicy.date, body: value.body)
    }

    static func copying(_ doc: Document) -> Self {
        Self(name: doc.title, body: doc.body, tags: doc.tags, attributes: doc.attributes)
    }

    func validate() throws {
        func nameField(_ value: String, _ label: String) throws {
            guard value.utf8.count <= TemplatePolicy.maxNameBytes, try value.checked(label, limit: Policy.maxName) == value
            else { throw Problem("\(label)过长或首尾有空白。") }
        }
        try nameField(name, "模板名称")
        if !title.isEmpty { try nameField(title, "文档标题") }
        guard body.utf8.count <= Policy.maxRecord, body.count <= Policy.maxNote,
              body.rangeOfCharacter(from: TemplatePolicy.invalid) == nil, !body.clean.isEmpty else {
            throw Problem("模板正文不能为空、含非法控制字符或超过 \(Policy.maxNote) 字。")
        }
        guard try Organization.tags(tags) == tags else { throw Problem("模板标签重复或格式无效。") }
        try Details.validateAttributes(attributes)
    }

    func expanded(at date: Date = Date(), zone: TimeZone = .current) throws -> Self {
        try validate()
        guard date > .distantPast, date < .distantFuture else { throw Problem("模板日期无效。") }
        let formatter = DateFormatter()
        formatter.locale = TemplatePolicy.locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = TemplatePolicy.dateFormat
        let day = formatter.string(from: date)
        formatter.dateFormat = TemplatePolicy.timeFormat
        let time = formatter.string(from: date)
        func expand(_ value: String) -> String {
            value.replacingOccurrences(of: TemplatePolicy.date, with: day)
                .replacingOccurrences(of: TemplatePolicy.time, with: time)
        }
        var result = self
        result.title = expand(title)
        result.body = expand(body)
        try result.validate()
        return result
    }

    /// Form the whole draft first. Invalid combined attributes or an oversized body
    /// must never mutate only some of the editor's bindings.
    func applying(to original: Document, at date: Date = Date(), zone: TimeZone = .current) throws -> Document {
        let material = try expanded(at: date, zone: zone)
        var result = original
        if original.title.isEmpty { result.title = material.title }
        result.body = try DocumentAddition.join(original.body, material.body)
        guard try Organization.tags(original.tags) == original.tags else { throw Problem("已有标签无效。") }
        var seen = Set(original.tags.map(Organization.key))
        let added = material.tags.filter { seen.insert(Organization.key($0)).inserted }
        result.tags = try Organization.tags(original.tags + added)
        try Details.validateAttributes(original.attributes)
        let names = Set(original.attributes.keys.map(Organization.key))
        for (key, value) in material.attributes where !names.contains(Organization.key(key)) {
            result.attributes[key] = value
        }
        try Details.validateAttributes(result.attributes)
        return result
    }
}

struct PersonalTemplate: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let pattern: TemplatePattern
}

enum TemplateChoice: Hashable {
    case preset(DocumentTemplate)
    case personal(UUID)
}

struct TemplateCatalogue {
    let presets: [DocumentTemplate]
    let local: [PersonalTemplate]
    let choice: TemplateChoice?
    let valid: Bool

    init(query: String, items: [PersonalTemplate], preferred: TemplateChoice) {
        valid = query.utf8.count <= TemplatePolicy.maxQueryBytes && query.count <= Policy.maxQuery &&
            query.rangeOfCharacter(from: .controlCharacters) == nil
        guard valid else {
            presets = []
            local = []
            choice = nil
            return
        }
        let term = query.clean
        presets = DocumentTemplate.allCases.filter { term.isEmpty || $0.rawValue.localizedCaseInsensitiveContains(term) }
        local = items.filter { term.isEmpty || $0.pattern.name.localizedCaseInsensitiveContains(term) }
        switch preferred {
        case .preset(let value) where presets.contains(value): choice = preferred
        case .personal(let id) where local.contains(where: { $0.id == id }): choice = preferred
        default: choice = presets.first.map(TemplateChoice.preset) ?? local.first.map { .personal($0.id) }
        }
    }

    var selected: TemplatePattern? {
        switch choice {
        case .preset(let preset): return .preset(preset)
        case .personal(let id): return local.first { $0.id == id }?.pattern
        case nil: return nil
        }
    }
}

