import Foundation

enum PlanQuadrantDiscovery {
    private enum Rank: Int { case preferredExclusive, exclusive, preferredMatching, matching }
    private enum Config {
        static let expectedCount = PlanQuadrant.allCases.count
        static let minFlatMatches = 2
        static let preferredNames = ["优先级", "四象限", "priority"]
    }

    static func suggestions(tags: [PlanFacet], exclusive: Set<String>) -> [PlanQuadrantConfig] {
        let valid = tags.filter { !$0.id.isEmpty && !$0.path.isEmpty }
        let children = Dictionary(grouping: valid, by: { Array($0.path.dropLast()) })
        var ranked: [(rank: Rank, index: Int, config: PlanQuadrantConfig)] = []
        var seenParents = Set<String>()
        for (index, parent) in valid.enumerated() where seenParents.insert(parent.id).inserted {
            let kids = children[parent.path] ?? []
            guard !kids.isEmpty else { continue }
            let preferred = isPreferred(parent.name)
            if exclusive.contains(parent.id) {
                guard kids.count == Config.expectedCount,
                      kids.allSatisfy({ (children[$0.path] ?? []).isEmpty }),
                      let map = mapExclusive(kids, excluding: parent.id) else { continue }
                ranked.append((preferred ? .preferredExclusive : .exclusive, index, PlanQuadrantConfig(parentTagID: parent.id, tagIDs: map)))
            } else {
                let map = mapMatched(kids, excluding: parent.id)
                guard map.count == Config.expectedCount else { continue }
                ranked.append((preferred ? .preferredMatching : .matching, index, PlanQuadrantConfig(parentTagID: parent.id, tagIDs: map)))
            }
        }

        if !ranked.isEmpty {
            return ranked.sorted {
                $0.rank != $1.rank ? $0.rank.rawValue < $1.rank.rawValue : $0.index < $1.index
            }.map(\.config)
        }

        let flatRoots = (children[[]] ?? []).filter { (children[$0.path] ?? []).isEmpty }
        let flat = mapMatched(flatRoots, excluding: nil)
        guard flat.count >= Config.minFlatMatches else { return [] }
        return [PlanQuadrantConfig(parentTagID: nil, tagIDs: flat)]
    }

    private static func isPreferred(_ name: String) -> Bool {
        Config.preferredNames.contains { name.lowercased().contains($0) }
    }

    private static func mapExclusive(_ tags: [PlanFacet], excluding parentID: String) -> [PlanQuadrant: String]? {
        var map: [PlanQuadrant: String] = [:]
        var used = Set<String>()
        var leftover: [PlanFacet] = []
        for tag in tags where tag.id != parentID && used.insert(tag.id).inserted {
            if let quadrant = PlanQuadrant.matching(tag.name) {
                guard map[quadrant] == nil else { return nil }
                map[quadrant] = tag.id
            } else {
                leftover.append(tag)
            }
        }
        let missing = PlanQuadrant.allCases.filter { map[$0] == nil }
        for (quadrant, tag) in zip(missing, leftover) {
            map[quadrant] = tag.id
        }
        return map.count == Config.expectedCount ? map : nil
    }

    private static func mapMatched(_ tags: [PlanFacet], excluding parentID: String?) -> [PlanQuadrant: String] {
        var map: [PlanQuadrant: String] = [:]
        var used = Set<String>()
        for tag in tags where tag.id != parentID && used.insert(tag.id).inserted {
            guard let quadrant = PlanQuadrant.matching(tag.name) else { continue }
            guard map[quadrant] == nil else { return [:] }
            map[quadrant] = tag.id
        }
        return map
    }
}
