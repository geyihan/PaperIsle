import Foundation
import OSLog
import IsleCore

/// A store is an immutable snapshot. Only publish a replacement snapshot to the UI
/// after a successful same-directory rename against the exact version we loaded.
struct TemplateStore: Sendable {
    private struct Archive: Codable {
        let schema: Int
        let items: [PersonalTemplate]

        func validate() throws {
            guard schema == TemplatePolicy.schema, Set(items.map(\.id)).count == items.count else {
                throw TemplatePolicy.unavailable
            }
            guard items.count <= TemplatePolicy.maxItems else { throw TemplatePolicy.full }
            var names = Set(DocumentTemplate.allCases.map { Organization.key($0.rawValue) })
            for item in items {
                _ = try item.pattern.expanded()
                guard names.insert(Organization.key(item.pattern.name)).inserted else { throw TemplatePolicy.duplicate }
            }
        }
    }

    private static let log = Logger(subsystem: Policy.subsystem, category: "templates")
    private let home: URL
    private let baseline: Data?
    let items: [PersonalTemplate]

    static func load(home: URL = Desktop.home) throws -> Self {
        do {
            let file = try LocalArchiveFile<TemplatePolicy>(home: home)
            let data = try file.read()
            let items: [PersonalTemplate]
            if let data {
                let archive = try JSONDecoder().decode(Archive.self, from: data)
                try archive.validate()
                items = archive.items
            } else { items = [] }
            log.info("Loaded local templates, count \(items.count, privacy: .public)")
            return Self(home: home, baseline: data, items: items)
        } catch {
            log.error("Invalid local template archive or location, writes disabled")
            throw TemplatePolicy.unavailable
        }
    }

    func saving(_ pattern: TemplatePattern, replacing id: UUID? = nil) throws -> Self {
        var next = items
        if let id {
            guard let prior = next.firstIndex(where: { $0.id == id }) else { throw TemplatePolicy.stale }
            next.remove(at: prior)
        }
        next.insert(.init(id: id ?? UUID(), pattern: pattern), at: next.startIndex)
        return try publish(next)
    }

    func removing(_ id: UUID) throws -> Self {
        guard items.contains(where: { $0.id == id }) else { throw TemplatePolicy.stale }
        return try publish(items.filter { $0.id != id })
    }

    private func publish(_ next: [PersonalTemplate]) throws -> Self {
        let archive = Archive(schema: TemplatePolicy.schema, items: next)
        let trace = UUID().uuidString
        Self.log.info("Template commit started \(trace, privacy: .public)")
        do {
            try archive.validate()
            let bytes = try JSONEncoder().encode(archive)
            guard bytes.count <= TemplatePolicy.maxBytes else { throw TemplatePolicy.full }
            let file = try LocalArchiveFile<TemplatePolicy>(home: home)
            try file.publish(bytes, replacing: baseline)
            Self.log.info("Template commit finished \(trace, privacy: .public), count \(next.count, privacy: .public)")
            return Self(home: home, baseline: bytes, items: next)
        } catch {
            Self.log.error("Template commit failed \(trace, privacy: .public)")
            throw error as? Problem ?? Problem("模板未保存，请检查本机目录权限和剩余磁盘空间。")
        }
    }
}
