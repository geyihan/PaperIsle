import Foundation
import IsleCore
import OSLog

/// Built-in extensions register their own settings and capabilities. A library
/// never declares extensions or grants permission to invoke them.
struct BuiltInExtension: Identifiable {
    enum Capability { case handoff, documentLinks }
    let id: String
    let name: String
    let summary: String
    let capabilities: Set<Capability>
    var enabledKey: String { "extensions.\(id).enabled" }
}

extension Notification.Name {
    static let omniFocusLinkChanged = Notification.Name("paperisle.omnifocus.linkChanged")
}

enum OmniFocusExtension {
    static let descriptor = BuiltInExtension(
        id: "omnifocus", name: "OmniFocus",
        summary: "向 OmniFocus 发送任务名和纸屿回链。任务链接仅保存在本机，关闭扩展后仍保留。",
        capabilities: [.handoff, .documentLinks]
    )
    static let enabledKey = descriptor.enabledKey
    static let log = Logger(subsystem: Policy.subsystem, category: descriptor.id)
    static let bundleIDs = ["com.omnigroup.OmniFocus4", "com.omnigroup.OmniFocus3"]
    static let maxLinks = 32

    // Only permit an OmniFocus task identifier. In particular, never dispatch a
    // pasted URL directly: another action such as /add or /paste can write data.
    private static let taskPrefix = "omnifocus:///task/"
    private static let identifierCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
    )
    private static let identifierLimit = 128
    private static let titleLimit = 200
    private static let byteLimit = 1024
    private static let addEndpoint = "omnifocus:///add"
    private static let backlinkEndpoint = "\(Desktop.scheme)://\(Desktop.host)/"
    private static let nameField = "name", noteField = "note"

    static func backlink(libraryID: UUID, documentID: UUID) -> String {
        backlinkEndpoint + libraryID.uuidString + "/" + documentID.uuidString
    }

    /// The standard /add action opens the draft. Do not request autosave.
    /// https://inside.omnifocus.com/url-schemes
    static func draftURL(title: String, libraryID: UUID, documentID: UUID) throws -> URL {
        guard title.utf8.count <= byteLimit, title.rangeOfCharacter(from: .newlines) == nil else {
            throw Problem("请缩短任务名称，并保持在一行内。")
        }
        let name = try title.checked("任务名称", limit: titleLimit)
        let note = backlink(libraryID: libraryID, documentID: documentID)
        var parts = URLComponents(string: addEndpoint)
        parts?.queryItems = [URLQueryItem(name: nameField, value: name), URLQueryItem(name: noteField, value: note)]
        // Some form-style parsers otherwise turn a literal plus sign into a space.
        let escaped = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = escaped
        guard let url = parts?.url else { throw Problem("无法生成 OmniFocus 链接。") }
        return url
    }

    static func taskURL(_ input: String) throws -> URL {
        guard input.utf8.count <= byteLimit, input.clean.hasPrefix(taskPrefix) else {
            throw Problem("请从 OmniFocus 复制单个任务链接，格式为 \(taskPrefix)…")
        }
        let identifier = input.clean.dropFirst(taskPrefix.count)
        guard !identifier.isEmpty, identifier.utf8.count <= identifierLimit,
              identifier.unicodeScalars.allSatisfy(identifierCharacters.contains),
              let url = URL(string: taskPrefix + identifier) else {
            throw Problem("任务链接无效。请使用 OmniFocus 的“复制为链接”。")
        }
        return url
    }

    static func isLinked(libraryID: UUID, documentID: UUID) -> Bool {
        let store = Links(libraryID: libraryID, documentID: documentID)
        return (try? store.read().isEmpty) == false
    }

    /// Scoped to local preferences, never serialised into shared documents.
    struct Links {
        private let key: String
        private let defaults: UserDefaults

        init(libraryID: UUID, documentID: UUID, defaults: UserDefaults = .standard) {
            key = "extensions.\(descriptor.id).links.\(libraryID.uuidString).\(documentID.uuidString)"
            self.defaults = defaults
        }

        func read() throws -> [URL] {
            guard let value = defaults.object(forKey: key) else { return [] }
            guard let strings = value as? [String], strings.count <= maxLinks else {
                throw Problem("本机的任务关联记录格式异常。")
            }
            let urls = try strings.map(taskURL)
            guard Set(urls).count == urls.count else { throw Problem("本机存在重复的任务关联记录。") }
            return urls
        }

        func add(_ input: String) throws -> [URL] {
            let url = try taskURL(input)
            var urls = try read()
            guard !urls.contains(url) else { throw Problem("当前文档已关联这条任务。") }
            guard urls.count < maxLinks else { throw Problem("每篇文档最多关联 \(maxLinks) 条任务。") }
            urls.append(url)
            return try persist(urls)
        }

        func remove(_ url: URL) throws -> [URL] {
            let urls = try read()
            guard urls.contains(url) else { throw Problem("这项关联已不存在。") }
            return try persist(urls.filter { $0 != url })
        }

        private func persist(_ urls: [URL]) throws -> [URL] {
            guard defaults.bool(forKey: enabledKey) else { throw Problem("请先启用 OmniFocus 扩展。") }
            if urls.isEmpty { defaults.removeObject(forKey: key) }
            else { defaults.set(urls.map(\.absoluteString), forKey: key) }
            log.info("Local task associations changed. Count \(urls.count)")
            NotificationCenter.default.post(name: .omniFocusLinkChanged, object: nil)
            return urls
        }
    }
}
