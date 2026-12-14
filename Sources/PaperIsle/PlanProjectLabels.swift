import Foundation

enum PlanProjectDisplay: String, CaseIterable, Codable, Sendable {
    case automatic, project, folder, lastThree, full

    static let label = "项目显示"
    fileprivate static let withParent = 2
    private static let recentLevels = 3

    var title: String {
        switch self {
        case .automatic: "自动（上级与项目）"
        case .project: "仅项目名"
        case .folder: "仅上级文件夹"
        case .lastThree: "最近三级"
        case .full: "完整路径"
        }
    }

    fileprivate func text(_ project: PlanFacet, depth: Int?) -> String {
        guard !project.path.isEmpty else { return PlanPolicy.unknown }
        switch self {
        case .automatic: return project.path.suffix(depth ?? Self.withParent).joined(separator: PlanPolicy.separator)
        case .project: return project.name
        case .folder: return project.path.dropLast().last ?? project.name
        case .lastThree: return project.path.suffix(Self.recentLevels).joined(separator: PlanPolicy.separator)
        case .full: return project.fullName
        }
    }
}

/// Display only. Project IDs continue to own selections, counts and assignments.
struct PlanProjectLabels: Sendable {
    private let display: PlanProjectDisplay
    private var depths = [String: Int]()
    private var suffixes = [String: String]()
    private var directory = [String: PlanFacet]()

    init() { display = .automatic }

    init(projects: [PlanFacet], display: PlanProjectDisplay) throws {
        try Task.checkCancellation()
        guard projects.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        self.display = display
        var unique = [String: PlanFacet]()
        var paths = [String: [String]]()
        for project in projects {
            try Task.checkCancellation()
            try project.validate()
            if let previous = unique[project.id] {
                guard previous.path == project.path else { throw PlanPolicy.invalid }
                continue
            }
            unique[project.id] = project
            paths[project.fullName, default: []].append(project.id)
        }

        directory = unique
        suffixes = try Self.distinguish(paths)
        guard display == .automatic else { return }

        // Sorting from the leaf makes the longest common suffix of any project
        // occur with one of its neighbours. Never split the rendered breadcrumb.
        let sorted = try unique.values.sorted { lhs, rhs in
            try Task.checkCancellation()
            return lhs.path.reversed().lexicographicallyPrecedes(rhs.path.reversed())
        }
        for (lhs, rhs) in zip(sorted, sorted.dropFirst()) {
            try Task.checkCancellation()
            let shared = zip(lhs.path.reversed(), rhs.path.reversed()).prefix { $0 == $1 }.count
            guard shared >= PlanProjectDisplay.withParent else { continue }
            for project in [lhs, rhs] {
                depths[project.id] = max(depths[project.id] ?? .zero, shared + 1)
            }
        }
    }

    // IDs are for deterministic ordering only. A path component may itself
    // contain the printed separator, so compare the final text here.
    static func distinguish(_ paths: [String: [String]]) throws -> [String: String] {
        var suffixes = [String: String]()
        for (name, ids) in paths where ids.count > 1 {
            var position = PlanArchivePolicy.firstPosition
            for id in ids.sorted() {
                try Task.checkCancellation()
                while paths[name + Self.ordinal(position)] != nil { position += 1 }
                suffixes[id] = Self.ordinal(position)
                position += 1
            }
        }
        return suffixes
    }

    private static func ordinal(_ position: Int) -> String { "（\(position)）" }

    func label(for project: PlanFacet) -> String {
        display.text(directory[project.id] ?? project, depth: depths[project.id]) + (suffixes[project.id] ?? "")
    }

    func fullLabel(for project: PlanFacet) -> String {
        (directory[project.id] ?? project).fullName + (suffixes[project.id] ?? "")
    }
}
