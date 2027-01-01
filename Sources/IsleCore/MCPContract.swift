/// Shared by the embedded stdio service and the app's capability check.
/// This version describes the tool contract, independently of the macOS bundle.
package enum MCPContract {
    package static let name = "paperisle-mcp"
    package static let version = "2.0.0"
    package static let rpc = "2.0"
    package static let modern = "2026-07-28"
    package static let preferredLegacy = "2025-11-25"
    package static let legacy = [preferredLegacy, "2025-06-18", "2025-03-26", "2024-11-05"]
    package static let versionKey = "io.modelcontextprotocol/protocolVersion"
    package static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    package static let serverKey = "io.modelcontextprotocol/serverInfo"
    package static let catalogTTLMilliseconds = 0
    package static let catalogScope = "private"
    package enum PlanTool: String, CaseIterable, Sendable {
        case projects = "list_plan_projects"
        case tasks = "list_plan_tasks"
        case review = "get_plan_review"
        case propose = "submit_plan_proposal"
    }

    package enum NoteTool: String, CaseIterable, Sendable {
        case targets = "list_note_targets"
        case propose = "submit_note_proposal"
    }

    package static let noteTools = Set(NoteTool.allCases.map(\.rawValue))

    // Public discovery and uncredentialed capability probes stay document-only.
    package static let planTools = Set(PlanTool.allCases.map(\.rawValue))
    package static let tools: Set<String> = [
        "list_libraries", "list_folders", "list_topics", "search_knowledge", "get_topic", "get_source", "get_image"
    ]
}
