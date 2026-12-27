import CryptoKit
import Foundation
import IsleCore

/// A confirmed pairing, never a write request. Neither the original Markdown
/// nor task titles are needed to check both sides against their last baseline.
struct SOPBinding: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let key: EntryKey
    let project: String
    let folders: [String]
    var nodes: [Node]

    struct Node: Codable, Equatable, Sendable, Identifiable {
        let id: UUID
        let parent: UUID?
        let remote: String
        let instance: UUID
        let position: Int
        let edition: Data
        let source: Data
        let external: Data
        let heading: Bool
        // Unselected and completed siblings are absent from the archive.
        // Keep the collision evidence without storing their titles.
        var duplicate: Bool?
    }

    static func digest(_ text: String) -> Data {
        edition(text.precomposedStringWithCanonicalMapping)
    }

    /// Offsets belong to the exact UTF-16 layout. Canonically equivalent
    /// titles may still have different code-unit lengths in the source.
    static func edition(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    private struct Destination: Hashable {
        let key: EntryKey
        let project: String
    }

    private struct Anchor: Hashable {
        let edition: Data
        let position: Int
    }

    func validate() throws {
        try Self.validate([self])
    }

    /// Validate the complete archive in one pass. This also runs when keeping
    /// a confirmed receipt after a cancellation, so it must not drop that receipt.
    static func validate(_ bindings: [SOPBinding]) throws {
        let invalid = SOPJournal.Policy.unavailable
        guard bindings.count <= PlanPolicy.maxRemote else { throw invalid }
        var records = Set<UUID>(), destinations = Set<Destination>()
        var identifiers = Set<UUID>(), remote = Set<String>(), instances = Set<UUID>()
        for binding in bindings {
            guard !binding.nodes.isEmpty,
                  binding.nodes.count <= PlanPolicy.maxRemote - identifiers.count,
                  records.insert(binding.id).inserted,
                  destinations.insert(Destination(key: binding.key, project: binding.project)).inserted,
                  SOPRun.validID(binding.project), binding.folders.count < PlanPolicy.maxDepth,
                  binding.folders.allSatisfy(SOPRun.validID),
                  Set(binding.folders).count == binding.folders.count else { throw invalid }

            // A parent must precede its children in this binding. A subsequent
            // edition may append a child at an offset used by an older edition.
            var ancestry = [UUID: (depth: Int, node: Node)]()
            var anchors = Set<Anchor>()
            for node in binding.nodes {
                guard SOPRun.validID(node.remote),
                      (.zero..<Policy.maxRecord).contains(node.position),
                      node.edition.count == SHA256.byteCount, node.source.count == SHA256.byteCount,
                      node.external.count == SHA256.byteCount,
                      identifiers.insert(node.id).inserted, remote.insert(node.remote).inserted,
                      instances.insert(node.instance).inserted,
                      anchors.insert(Anchor(edition: node.edition, position: node.position)).inserted
                else { throw invalid }
                let depth: Int
                if let parent = node.parent {
                    guard let previous = ancestry[parent], !node.heading || previous.node.heading,
                          previous.node.edition != node.edition || previous.node.position < node.position
                    else { throw invalid }
                    depth = previous.depth + OmniWritePolicy.one
                } else {
                    depth = .zero
                }
                guard depth < PlanPolicy.maxDepth else { throw invalid }
                ancestry[node.id] = (depth, node)
            }
        }
    }
}
