import Foundation

/// Customer screens live only inside a selected folder. The other outlines
/// keep their existing task/document switch and creation-reveal behavior.
enum CustomerWorkbenchPane: String, CaseIterable, Sendable {
    case overview = "客户工作台", projects = "项目", pending = "待办"
    case deliveries = "交付成果", documents = "关联文档", tasks = "全部任务"

    var usesWorkbench: Bool {
        switch self {
        case .overview, .projects, .pending, .deliveries: true
        case .documents, .tasks: false
        }
    }

    func selecting(_ key: OmniProjectIndex.Key?) -> Self {
        switch key {
        case .folder: .overview
        case .inbox: .tasks
        case .project, nil: self == .documents ? .documents : .tasks
        }
    }
}

/// Changes to the outline search or folding must never narrow the customer
/// summary. Reuse it until the next deadline, day boundary or clock change.
struct CustomerWorkbenchKey: Equatable, Sendable {
    let version: UUID
    let folderID: String
    let sources: CustomerSources
    let zone: TimeZone
    let clock: UUID

    func canReuse(_ previous: Self?, nextRefresh: Date, now: Date) -> Bool {
        self == previous && now < nextRefresh
    }
}

/// Save the folder together with the source choice when the plan view is
/// recreated. A source switch without a live customer must stay Omni-only.
struct CustomerWorkbenchLocation: Equatable, Sendable {
    let folderID: String?
    let sources: CustomerSources

    init(folderID: String?, sources: CustomerSources) {
        self.folderID = folderID
        self.sources = folderID == nil ? .omni : sources
    }

    func contains(_ projectID: String, catalog: OmniCatalog?) -> Bool {
        guard let folderID, let catalog else { return false }
        let scope = OmniCustomerScope(folderID: folderID, projectID: projectID, sources: sources)
        return (try? catalog.contains(scope)) == true
    }
}
