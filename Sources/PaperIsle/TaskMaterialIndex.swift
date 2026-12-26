import Foundation

internal struct TaskMaterialIndex: Sendable {
    private let tasksByDocument: [EntryKey: [UUID]]
    private let documentsByTask: [UUID: [EntryKey]]

    internal init(items: [PlanItem]) {
        var tasksByDocument: [EntryKey: [UUID]] = [:]
        var documentsByTask: [UUID: [EntryKey]] = [:]
        var seenTaskIDs = Set<UUID>()
        documentsByTask.reserveCapacity(items.count)
        seenTaskIDs.reserveCapacity(items.count)

        for item in items {
            guard !item.missing else { continue }
            guard seenTaskIDs.insert(item.id).inserted else { continue }
            let keys = item.documentKeys
            guard !keys.isEmpty else { continue }

            documentsByTask[item.id] = keys
            for key in keys {
                tasksByDocument[key, default: []].append(item.id)
            }
        }

        self.tasksByDocument = tasksByDocument
        self.documentsByTask = documentsByTask
    }

    internal func tasks(for key: EntryKey) -> [UUID] {
        tasksByDocument[key] ?? []
    }

    internal func documents(for taskID: UUID) -> [EntryKey] {
        documentsByTask[taskID] ?? []
    }
}
