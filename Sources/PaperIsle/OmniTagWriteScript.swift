import Foundation
import IsleCore
import OSLog

/// A tag request carries no tasks, documents, notes or executable strings.
struct OmniTagPlan: Encodable, Equatable, Sendable {
    static let defaultParent = "优先级"
    static let stale = Problem("标签目录已变化、存在重名或已停用。请刷新后重新核对。")
    static let uncertain = "无法核对四象限标签组。请先完整刷新并核对 OmniFocus，勿重复创建。"
    struct Node: Encodable, Equatable, Sendable {
        let name: String
        let existing: String?
    }
    let parent: Node
    let children: [Node]
    let wasExclusive: Bool
    let enableExclusive: Bool
    let version: UUID
    let existingChildren: [String]
    var additions: Int { ([parent] + children).filter { $0.existing == nil }.count }
    var writes: Bool { additions > .zero || enableExclusive }

    init(parent name: String, names: [String], exclusive: Bool, version: UUID, catalog: OmniCatalog?) throws {
        guard let catalog, catalog.supportsWriting, let tags = catalog.tags,
              let dropped = catalog.droppedTagIDs, let groups = catalog.mutuallyExclusiveTagIDs else {
            throw OmniWritePolicy.refresh
        }
        _ = try OmniCatalog.tagPaths(tags)
        guard names.count == PlanQuadrant.allCases.count else { throw PlanPolicy.invalid }
        for text in [name] + names {
            try PlanPolicy.check(text, "标签名称", limit: PlanPolicy.maxFacet)
            guard text.rangeOfCharacter(from: PlanPolicy.tagSeparator) == nil else { throw PlanPolicy.invalid }
        }
        guard Set(names.map(Organization.key)).count == names.count else { throw Problem("四个子标签不能重名。") }
        func lookup(_ name: String, in scope: [PlanFacet]) throws -> Node {
            let key = Organization.key(name)
            let same = scope.filter { Organization.key($0.name) == key }
            if let tag = same.first {
                guard same.count == OmniWritePolicy.one, tag.name == name, !dropped.contains(tag.id) else { throw Self.stale }
                return Node(name: name, existing: tag.id)
            }
            return Node(name: name, existing: nil)
        }
        let root = try lookup(name, in: tags.filter { $0.path.count == OmniWritePolicy.one })
        let direct = tags.filter { $0.path.dropLast().elementsEqual([name]) }
        parent = root
        children = try names.map { try lookup($0, in: direct) }
        existingChildren = direct.map(\.id)
        wasExclusive = root.existing.map(groups.contains) ?? false
        let shared = !Set(existingChildren).isSubset(of: Set(children.compactMap(\.existing)))
        enableExclusive = !wasExclusive && exclusive && !shared
        self.version = version
        guard tags.count + additions <= OmniCatalog.maxTags else { throw PlanArchivePolicy.full }
    }

    struct Receipt: Decodable, Sendable {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case parentID, childIDs, mutuallyExclusiveApplied
        }
        let parentID: String
        let childIDs: [String]
        let mutuallyExclusiveApplied: Bool
    }

    func binding(receipt: Receipt, catalog: OmniCatalog?) throws -> PlanQuadrantConfig {
        guard let tags = catalog?.tags, let blocked = catalog?.droppedTagIDs,
              let groups = catalog?.mutuallyExclusiveTagIDs, receipt.childIDs.count == children.count,
              groups.contains(receipt.parentID) == receipt.mutuallyExclusiveApplied,
              !wasExclusive || receipt.mutuallyExclusiveApplied else { throw Self.stale }
        let paths = try OmniCatalog.tagPaths(tags)
        guard Set(tags.filter { $0.path.dropLast().elementsEqual([parent.name]) }.map(\.id)) ==
              Set(existingChildren).union(receipt.childIDs) else { throw Self.stale }
        func check(_ node: Node, _ id: String, _ prefix: [String]) throws {
            guard !blocked.contains(id), paths[id] == prefix + [node.name],
                  node.existing == nil || node.existing == id else { throw Self.stale }
        }
        try check(parent, receipt.parentID, [])
        for (child, id) in zip(children, receipt.childIDs) { try check(child, id, [parent.name]) }
        let config = PlanQuadrantConfig(parentTagID: receipt.parentID,
            tagIDs: Dictionary(uniqueKeysWithValues: zip(PlanQuadrant.allCases, receipt.childIDs)))
        try config.validate()
        return config
    }
}

enum OmniTagWriteScript {
    static let expression = #"""
    function createGroup(request) {
        let started = false
        const fail = failure => JSON.stringify({failure})
        const id = tag => tag == null ? null : tag.id.primaryKey
        const key = name => name.trim().normalize('NFC').toLowerCase()
        const limit = \#(OmniCatalog.maxTags)
        try {
            const all = flattenedTags
            const children = request.children
            if (children.length !== \#(PlanQuadrant.allCases.count) ||
                new Set(children.map(node => key(node.name))).size !== children.length) return fail('invalid')
            function lookup(expected, parent) {
                const matches = all.filter(t => id(t.parent) === id(parent) && key(t.name) === key(expected.name))
                if (!matches.length && !expected.existing) return null
                const tag = matches[0]
                if (matches.length !== 1 || id(tag) !== expected.existing ||
                    tag.name.trim() !== expected.name || tag.status === Tag.Status.Dropped) throw Error()
                return tag
            }
            let group = lookup(request.parent, null)
            const existing = new Set(request.existingChildren)
            const direct = group ? all.filter(t => id(t.parent) === id(group)) : []
            if (direct.length !== existing.size || direct.some(t => !existing.has(id(t))) ||
                !!(group && group.childrenAreMutuallyExclusive === true) !== request.wasExclusive) return fail('stale')
            const found = children.map(node => group ? lookup(node, group) : null)
            const selected = new Set(found.filter(Boolean).map(id))
            if (request.enableExclusive && direct.some(t => !selected.has(id(t)))) return fail('stale')
            if (all.length + (group ? 0 : 1) + found.filter(t => !t).length > limit) return fail('invalid')
            started = true
            if (!group) group = new Tag(request.parent.name, null)
            const result = children.map((node, i) => found[i] || new Tag(node.name, group.ending))
            if (request.enableExclusive && 'childrenAreMutuallyExclusive' in group) {
                // Some OmniFocus versions expose only a getter. Never assume a setter worked.
                try { group.childrenAreMutuallyExclusive = true }
                catch (_) { if (group.childrenAreMutuallyExclusive === true) return fail('partial') }
            }
            return JSON.stringify({parentID:id(group),childIDs:result.map(id),
                mutuallyExclusiveApplied:group.childrenAreMutuallyExclusive === true})
        } catch (_) { return fail(started ? 'partial' : 'stale') }
    }
    """#
    static let source = OmniTaskWriteScript.program(expression)

    struct Failure: Decodable { let failure: String }
    static func send(_ plan: OmniTagPlan, transport: @escaping OmniTaskWriter.Transport) async throws -> OmniTagPlan.Receipt {
        guard let data = try? JSONEncoder().encode(plan), data.count <= OmniFocusScript.inputLimit,
              !Task.isCancelled else { throw TaskNotCreated("标签请求已取消或超出容量。") }
        let output = try await OmniAutomation.perform { try transport(data) }
        guard output.count <= OmniFocusScript.outputLimit else { throw Problem(OmniTagPlan.uncertain) }
        let decoder = JSONDecoder()
        if let failure = try? decoder.decode(Failure.self, from: output) {
            guard OmniReceiptEnvelope.matches(output, fields: OmniWritePolicy.one) else {
                throw Problem(OmniTagPlan.uncertain)
            }
            switch failure.failure {
            case "stale", "invalid": throw TaskNotCreated(OmniTagPlan.stale.message)
            case "unavailable", "permission": throw TaskNotCreated("无法访问 OmniFocus，请检查扩展和自动化授权。")
            default: throw Problem(OmniTagPlan.uncertain)
            }
        }
        typealias Receipt = OmniTagPlan.Receipt
        guard OmniReceiptEnvelope.matches(output, fields: Receipt.CodingKeys.allCases.count),
              let receipt = try? decoder.decode(Receipt.self, from: output),
              receipt.childIDs.count == plan.children.count,
              TaskLinkPolicy.validID(receipt.parentID), receipt.childIDs.allSatisfy(TaskLinkPolicy.validID),
              !receipt.childIDs.contains(receipt.parentID), Set(receipt.childIDs).count == receipt.childIDs.count
        else { throw Problem(OmniTagPlan.uncertain) }
        return receipt
    }
}
