import Foundation
import IsleCore

enum MarkdownPolicy {
    static let schema = 7
    private static let uuidFields = [8, 4, 4, 4, 12]
    static let metadata = ".paperisle"
    static let anchor = ".paperisle-folder"
    static let separator = "/"
    static let root = "."
    static let ext = ".json"
    static let markdown = ".md"
    static let invalid = Problem("Markdown 库的身份或元数据不完整，请检查目录锚点和文档头部。未改写文件。")
    static let duplicate = Problem("检测到重复的文档或目录标识。请为副本移除重复标识后再刷新，原关联不会自动转给副本。")
    static let unconfirmed = Problem("存在尚未确认身份的 Markdown 或文件夹。请在知识库菜单中确认身份，再编辑或授权。")
    static let unsupported = Problem("请使用普通的 Markdown 文件名，避免保留名称、超长标题和仅大小写不同的重名。")
    static let staleGrant = Problem("知识库或目录身份已变化。已暂停读取，请核对目录后撤销并重新授权。")
    static let conflict = Problem("外部程序已修改文件。请保留草稿并刷新后重试。")
    static let imageConflict = Problem("正文中的相对路径与文档配图路径冲突。请重新插入图片，或将示例放在代码块中。")

    static func record(_ id: UUID) -> String { metadata + separator + id.uuidString + ext }

    static func recordID(_ name: String) -> UUID? {
        guard name.hasSuffix(ext), let id = UUID(uuidString: String(name.dropLast(ext.count))),
              name == id.uuidString + ext else { return nil }
        return id
    }

    static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard data.count <= Policy.maxRecord else { throw Organization.manifestTooLarge }
        return data
    }

    /// Lengths and ordering are fixed by the JSON encoding. These are content
    /// fingerprints, never authentication credentials or substitutes for anchors.
    static func identifier(_ parts: [String]) throws -> UUID {
        let hex = LibraryFormat.sha(try JSONEncoder().encode(parts))
        var start = hex.startIndex
        var fields = [String]()
        for size in uuidFields {
            let end = hex.index(start, offsetBy: size)
            fields.append(String(hex[start..<end]))
            start = end
        }
        guard let id = UUID(uuidString: fields.joined(separator: "-")) else { throw invalid }
        return id
    }

    struct Marker: Codable {
        let schema: Int
        let id: UUID
        let name: String
        init(id: UUID, name: String) {
            self.schema = MarkdownPolicy.schema
            self.id = id
            self.name = name
        }
    }

    /// No list of files, tags, titles or document bodies. A record is only
    /// necessary for data that cannot be inferred from a Markdown file.
    struct Record: Codable {
        var sources: [LibraryFormat.Original]?
        var attributes: [String: String]?
        var references: [String: UUID]?
        var position: Int?
        var slot: WikiSlot?
        var displayTitle: String?
        var stem: String?
        var owner: UUID?
        var profile: FolderProfile?
        var order: Int?
        var empty: Bool {
            sources == nil && attributes == nil && references == nil && position == nil &&
                slot == nil && displayTitle == nil && profile == nil && order == nil
        }
    }
}
