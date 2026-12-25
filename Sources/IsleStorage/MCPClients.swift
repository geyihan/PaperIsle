import Foundation
import Security
import IsleCore

extension MCPAccess {
    package static let tokenEnvironment = "PAPERISLE_MCP_TOKEN"
    package static let nameLimit = 48
    static let clientLimit = 32

    enum ClientPolicy {
        static let schema = 2
        static let requireScope = CodingUserInfoKey(rawValue: "MCPAccess.requireScope")
        static let tokenBytes = 32
        static let digits = "0123456789abcdef"
        static let invalid = Problem("本机客户端授权记录无效，已停止读取。")
        static let denied = Problem("客户端未获授权或配置已失效。")
        static let stale = Problem("客户端授权已改变，请刷新后再操作。")
        static let random = Problem("无法创建独立凭据，原授权保持不变。")
        static let name = Problem("请为客户端填写不重复的名称，最多 \(nameLimit) 字。")
        static let full = Problem("本机最多可登记 \(clientLimit) 个客户端。")
        static let envelopeKeys: Set<String> = ["schema", "pending", "clients"]
        static let clientKeys: Set<String> = ["id", "name", "revision", "digest", "grants"]

        static func validHex(_ text: String) -> Bool {
            text.utf8.count == tokenBytes * 2 && text.utf8.allSatisfy { digits.utf8.contains($0) }
        }

        static func validName(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.count <= nameLimit * 4 && text.count <= nameLimit &&
            text == text.clean && text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        }
    }

    /// Only a digest is needed after startup. Wire metadata never supplies identity.
    package struct Key: Sendable {
        let digest: String
        package init?(_ value: String?) {
            guard let value, ClientPolicy.validHex(value) else { return nil }
            digest = LibraryFormat.sha(Data(value.utf8))
        }

        static func generate() throws -> String {
            var bytes = [UInt8](repeating: .zero, count: ClientPolicy.tokenBytes)
            let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
                guard let base = buffer.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
            }
            guard status == errSecSuccess else { throw ClientPolicy.random }
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    package struct Client: Codable, Equatable, Identifiable, Sendable {
        package let id: UUID
        package let name: String
        let digest: String
        package internal(set) var revision: UUID
        package internal(set) var grants: [Grant]
    }

    /// The plaintext is returned once to the local configuration generator.
    package struct Issuance: Sendable {
        package let client: Client
        package let token: String
    }

    package struct Catalog: Codable, Equatable, Sendable {
        var schema = ClientPolicy.schema
        package internal(set) var pending: [Grant] = []
        package internal(set) var clients: [Client] = []

        var isEmpty: Bool { clients.isEmpty && pending.isEmpty }

        func validate() throws {
            guard schema == ClientPolicy.schema, clients.count <= clientLimit,
                  Set(clients.map(\.id)).count == clients.count,
                  Set(clients.map(\.digest)).count == clients.count,
                  Set(clients.map { $0.name.lowercased() }).count == clients.count,
                  clients.allSatisfy({ ClientPolicy.validHex($0.digest) && ClientPolicy.validName($0.name) })
            else { throw ClientPolicy.invalid }
            for records in [pending] + clients.map(\.grants) {
                guard records.count <= maxLibraries, Set(records.map(\.id)).count == records.count,
                      try Set(records.map { try direct($0.url) }).count == records.count
                else { throw ClientPolicy.invalid }
            }
        }

        static func decode(_ data: Data) throws -> Self {
            let decoder = JSONDecoder()
            let value: Self
            if let old = try? decoder.decode([Grant].self, from: data) {
                // Old files are migration candidates only, never active grants.
                value = Self(pending: old)
            } else {
                guard let map = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      Set(map.keys) == ClientPolicy.envelopeKeys,
                      let clients = map["clients"] as? [[String: Any]], clients.count <= clientLimit,
                      clients.allSatisfy({ Set($0.keys) == ClientPolicy.clientKeys })
                else { throw ClientPolicy.invalid }
                guard let key = ClientPolicy.requireScope else { throw ClientPolicy.invalid }
                decoder.userInfo[key] = true
                value = try decoder.decode(Self.self, from: data)
            }
            try value.validate()
            return value
        }

        func index(of client: Client) throws -> Int {
            guard let index = clients.firstIndex(of: client) else { throw ClientPolicy.stale }
            return index
        }

        mutating func update(_ client: Client, _ change: (inout [Grant]) throws -> Void) throws {
            let index = try index(of: client)
            try change(&clients[index].grants)
            if clients[index].grants != client.grants { clients[index].revision = UUID() }
        }
    }
}
