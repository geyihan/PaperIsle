import IslePlanning

typealias PlanDependency = IslePlanning.PlanDependency
typealias PlanDependencyValidator = IslePlanning.PlanDependencyValidator

extension PlanDependencyValidator {
    /// The application defines which records participate in the graph.
    /// Do not traverse the archive for an empty or oversized edge list.
    static func validate(_ dependencies: [PlanDependency], items: [PlanItem]) throws {
        let active = items.lazy.filter { !$0.missing && $0.status.countsAsWork }.map(\.id)
        try validate(dependencies, activeIDs: active)
    }
}
