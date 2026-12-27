import CryptoKit
import Foundation
import IsleCore

struct SOPFieldIssue: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Only the original ancestry needed to attach NEW steps is reused. An
/// unrelated completed sibling must not prevent additions elsewhere.
struct SOPSelection {
    let reused: [(SOPOutline.Node, SOPBinding.Node)]
    let additions: [SOPOutline.Node]
    let edition: Data

    init(preview: SOPPreview, project: String, selection: Set<Int>, binding: SOPBinding?) throws {
        guard binding == nil || (binding?.key == preview.source.key && binding?.project == project &&
              binding?.folders == preview.projects.folders(of: project)) else { throw SOPJournal.Policy.stale }
        edition = preview.outline.edition
        let match = try SOPMatching(binding: binding, nodes: preview.outline.inspectionNodes, edition: edition)
        guard selection.isDisjoint(with: match.ambiguous) else { throw SOPJournal.Policy.ambiguous }
        let chosen = try preview.selected(projectIDs: [project], nodes: selection,
                                          reused: Set(match.matched.keys))
        let fresh = chosen.filter { match.matched[$0.id] == nil }
        guard !fresh.isEmpty else { throw SOPJournal.Policy.unchanged }
        var parents = Set(fresh.compactMap(\.parentID))
        for row in chosen.reversed() where parents.contains(row.id) {
            if let parent = row.parentID { parents.insert(parent) }
        }
        reused = chosen.compactMap { node in
            guard parents.contains(node.id), let link = match.matched[node.id] else { return nil }
            return (node, link)
        }
        additions = fresh
    }
}

/// A run keeps enough non-text evidence to close after the source changed.
/// The binding and the journal share one atomic replacement on close.
struct SOPLineage: Codable, Equatable, Sendable {
    struct Mark: Codable, Equatable, Sendable {
        let id: UUID
        let signature: Data
        let heading: Bool
        var outgoing: Data?
        var fields: Data?
        var duplicate: Bool?
    }
    let bindingID: UUID
    let folders: [String]
    let edition: Data
    private(set) var marks: [Mark]
    let reused: Int
    // New steps are append-only. The last existing node identifies the
    // reviewed revision, even if a later batch used different source offsets.
    private let priorTail: UUID?

    init(preview: SOPPreview, project: String, binding: SOPBinding?, nodes: [SOPOutline.Node],
         prior: [SOPBinding.Node]) {
        let targetID = binding?.id ?? UUID()
        bindingID = targetID
        folders = preview.projects.folders(of: project)
        edition = preview.outline.edition
        reused = prior.count
        priorTail = binding?.nodes.last?.id ?? targetID
        let duplicates = SOPMatching.duplicatePositions(in: preview.outline)
        marks = nodes.enumerated().map { index, row in
            Mark(id: prior.indices.contains(index) ? prior[index].id : UUID(),
                 signature: SOPBinding.digest(row.title), heading: row.kind == .heading,
                 duplicate: duplicates.contains(row.id) ? true : nil)
        }
    }

    func checkPrior(_ binding: SOPBinding?) throws {
        guard priorTail == nil || priorTail == (binding?.nodes.last?.id ?? bindingID)
        else { throw SOPJournal.Policy.stale }
    }

    mutating func seal(_ nodes: [SOPOutline.Node], catalog: OmniCatalog) throws {
        guard marks.count == nodes.count else { throw SOPJournal.Policy.stale }
        var resolver = SOPTaskAttributes.Resolver(catalog: catalog, zone: .current, indexTasks: false)
        for (index, node) in nodes.enumerated() {
            try Task.checkCancellation()
            let attributes: SOPTaskAttributes
            do { attributes = try SOPTaskAttributes(node, resolver: &resolver) }
            catch let problem as Problem { throw SOPFieldIssue(message: problem.message) }
            marks[index].outgoing = SOPBinding.digest(attributes.title)
            marks[index].fields = try Self.hash(attributes)
        }
    }

    static func hash(_ fields: SOPTaskAttributes) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return Data(SHA256.hash(data: try encoder.encode(fields)))
    }

    func validate(_ run: SOPRun) throws {
        guard marks.count == run.steps.count, Set(marks.map(\.id)).count == marks.count,
              marks.allSatisfy({ ($0.fields == nil) == (marks.first?.fields == nil) }),
              edition.count == SHA256.byteCount, marks.allSatisfy({
                  $0.signature.count == SHA256.byteCount && (($0.outgoing == nil && $0.fields == nil) ||
                  ($0.outgoing?.count == SHA256.byteCount && $0.fields?.count == SHA256.byteCount))
              }),
              (.zero...run.confirmed.count).contains(reused), reused < marks.count,
              folders.count < PlanPolicy.maxDepth, Set(folders).count == folders.count,
              folders.allSatisfy(SOPRun.validID) else { throw SOPJournal.Policy.unavailable }
    }

    func check(_ nodes: [SOPOutline.Node], in preview: SOPPreview, project: String) throws {
        guard folders == preview.projects.folders(of: project), edition == preview.outline.edition,
              marks.count == nodes.count, zip(marks, nodes).allSatisfy({
                  $0.signature == SOPBinding.digest($1.title) && $0.heading == ($1.kind == .heading)
              }) else { throw SOPJournal.Policy.stale }
    }

    func merging(_ run: SOPRun, into bindings: [SOPBinding]) throws -> [SOPBinding] {
        try run.validate()
        var result = bindings
        let prior = result.firstIndex { $0.key == run.key && $0.project == run.project }
        try checkPrior(prior.map { result[$0] })
        var binding = prior.map { result[$0] } ?? SOPBinding(id: bindingID, key: run.key, project: run.project,
                                                            folders: folders, nodes: [])
        guard binding.id == bindingID, binding.folders == folders else { throw SOPJournal.Policy.stale }
        var ancestors = [Int: UUID]()
        var inherited = [UUID: SOPBinding.Node]()
        if reused > .zero {
            let keys = Set(marks.prefix(reused).map(\.id))
            for node in binding.nodes where keys.contains(node.id) {
                guard inherited.updateValue(node, forKey: node.id) == nil else { throw SOPJournal.Policy.stale }
            }
        }
        for index in run.confirmed.indices {
            let step = run.steps[index], mark = marks[index]
            let parent = step.parent.flatMap { ancestors[$0] }
            guard step.parent == nil || parent != nil else { throw SOPJournal.Policy.stale }
            ancestors[step.position] = mark.id
            if index < reused {
                guard let old = inherited[mark.id], old.parent == parent, old.remote == run.confirmed[index],
                      old.instance == run.instances[index], old.source == mark.signature,
                      old.heading == mark.heading, old.external == (mark.outgoing ?? mark.signature)
                else { throw SOPJournal.Policy.stale }
                continue
            }
            binding.nodes.append(.init(id: mark.id, parent: parent, remote: run.confirmed[index],
                                       instance: run.instances[index], position: step.position, edition: edition,
                                       source: mark.signature, external: mark.outgoing ?? mark.signature,
                                       heading: mark.heading, duplicate: mark.duplicate))
        }
        if let prior { result[prior] = binding }
        else if !binding.nodes.isEmpty { result.append(binding) }
        try SOPBinding.validate(result)
        return result
    }
}

extension SOPRun {
    func checkedFields(_ node: SOPOutline.Node, index: Int, catalog: OmniCatalog) throws -> SOPTaskAttributes {
        var resolver = SOPTaskAttributes.Resolver(catalog: catalog, zone: .current, indexTasks: false)
        return try checkedFields(node, index: index, resolver: &resolver)
    }

    func checkedFields(_ node: SOPOutline.Node, index: Int,
                       resolver: inout SOPTaskAttributes.Resolver) throws -> SOPTaskAttributes {
        let values = try SOPTaskAttributes(node, resolver: &resolver)
        if let lineage, lineage.marks.indices.contains(index), let signature = lineage.marks[index].fields {
            guard try SOPLineage.hash(values) == signature,
                  lineage.marks[index].outgoing == SOPBinding.digest(values.title) else { throw SOPJournal.Policy.stale }
        } else {
            // A legacy reservation only confirmed a literal title.
            guard values.title.utf8.elementsEqual(node.title.utf8),
                  values.tagIDs.isEmpty, values.planned == nil, values.due == nil,
                  values.estimatedMinutes == nil, values.flagged == nil else { throw SOPJournal.Policy.stale }
        }
        return values
    }
}
