import Foundation
import IsleCore
import OSLog

/// Every entry owns its document identities. A batch is a preview only, never
/// a command to send multiple remote mutations or overwrite existing notes.
struct ProjectTemplateBatch: Sendable {
    struct Entry: Identifiable, Sendable {
        let project: PlanFacet
        let template: ProjectTemplate
        var id: String { project.id }
    }
    enum Rule {
        static let limit = 10
        static let selection = Problem("请选择同一目录内的活动项目，每批最多 \(limit) 个。")
        static let duplicate = Problem("生成结果包含同名资料。请拆分项目或调整名称，未保存任何内容。")
        static let invalid = Problem("目标项目、知识库或授权已变化，请重新核对。已保存资料将保留。")
    }
    let entries: [Entry]
    let folders: [String]
    let zone: String

    init(directory: SOPProjects, ids: [String], pattern: String, customer: String, start: Date,
         calendar: Calendar) throws {
        guard !ids.isEmpty, ids.count <= Rule.limit, Set(ids).count == ids.count, let first = ids.first else {
            throw Rule.selection
        }
        let path = directory.folders(of: first)
        var results = [Entry](), titles = Set<String>(), total = Int.zero
        for id in ids {
            try Task.checkCancellation()
            guard SOPRun.validID(id), directory.labels[id] != nil, directory.folders(of: id) == path,
                  let project = directory.options.first(where: { $0.id == id }) else { throw Rule.selection }
            let value = try ProjectTemplate(pattern: pattern, customer: customer, project: project.name,
                                            start: start, calendar: calendar)
            for doc in value.documents {
                guard titles.insert(Organization.key(doc.title)).inserted else { throw Rule.duplicate }
                total += doc.body.utf8.count
                guard total <= Policy.maxBatchBytes else { throw TaskPaperBatchLimit.exceeded }
            }
            results.append(Entry(project: project, template: value))
        }
        entries = results
        folders = path
        zone = calendar.timeZone.identifier
    }

    func check(_ directory: SOPProjects, zone: TimeZone) throws {
        guard zone.identifier == self.zone, entries.allSatisfy({ row in
            directory.options.contains(row.project) && directory.folders(of: row.id) == folders
        }) else { throw Rule.invalid }
    }

    private enum TaskPaperBatchLimit {
        static let exceeded = Problem("生成的配套资料过大，请缩小批次。")
    }
}

@MainActor
final class ProjectTemplateWorkspace: ObservableObject {
    /// Reuse the directory validated off the main actor only for the exact
    /// workspace, customer and generation from which it was resolved.
    struct Resolution {
        let owner: ObjectIdentifier
        let customer: OmniCustomerScope?
        let version: UUID
        let projects: SOPProjects

        fileprivate init(owner: ObjectIdentifier, customer: OmniCustomerScope?, version: UUID,
                         projects: SOPProjects) {
            self.owner = owner
            self.customer = customer
            self.version = version
            self.projects = projects
        }
    }
    struct Confirmation {
        let version: UUID
        let revision: UUID
    }
    let model: Workspace
    let customer: OmniCustomerScope?
    let permit: OmniAutomation.Permit
    @Published private(set) var directory: SOPProjects?
    @Published private(set) var batch: ProjectTemplateBatch?
    @Published private(set) var busy = false
    @Published private(set) var revoked = false
    @Published var issue: String?
    @Published var library: UUID?
    @Published var project: String?
    @Published var selected: UUID?
    @Published private(set) var notes = [UUID: ProjectTemplateNote]()
    private var fixedLibrary: Mount?
    var pendingNotes: Bool { notes.values.contains { $0.saved != nil && !$0.linked } }
    private var job: Task<Void, Never>?

    init(_ model: Workspace, customer: OmniCustomerScope?) {
        self.model = model
        self.customer = customer
        permit = model.omniRefresh.permit
        library = model.writable.first(where: { $0.mode == .local })?.id ?? model.writable.first?.id
    }

    var page: ProjectTemplateBatch.Entry? { batch?.entries.first { $0.id == project } }
    var output: ProjectTemplate.Output? { page?.template.documents.first { $0.id == selected } }
    var taskDestination: Mount? {
        guard let fixedLibrary, library == fixedLibrary.id, !revoked,
              model.writable.contains(where: {
                  $0.mount == fixedLibrary && $0.mount.path.utf8.elementsEqual(fixedLibrary.path.utf8)
              }) else { return nil }
        return fixedLibrary
    }

    func watch() async {
        let access = SOPAccess(model, customer: customer)
        let version = model.plans.generation
        do {
            try access.check()
            directory = try await resolve(displayOnly: true).projects
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await access.monitor() }
                group.addTask { [model] in try await model.plans.monitorRevision(version) }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            guard !Task.isCancelled, model.plans.generation == version else { return }
            revoked = true
            batch = nil
            directory = nil
            cancel()
            issue = ProjectTemplateBatch.Rule.invalid.message
        }
    }

    func cancel() { job?.cancel() }

    func reset() {
        guard !busy else { return }
        batch = nil
        selected = nil
        notes = [:]
        fixedLibrary = nil
        issue = nil
    }

    private func resolve(displayOnly: Bool = false) async throws -> Resolution {
        func check() throws {
            // A verified child write publishes the plan generation just before
            // the write lease is released. Only a read-only refresh may overlap it.
            if displayOnly {
                guard model.companionEnabled, permit.current, model.plans.issue == nil else {
                    throw ProjectTemplateBatch.Rule.invalid
                }
            } else {
                try SOPPreview.checkAccess(model, permit: permit)
            }
        }
        try Task.checkCancellation()
        guard !revoked else { throw ProjectTemplateBatch.Rule.invalid }
        try check()
        let store = model.plans, access = SOPAccess(model, customer: customer)
        let version = store.generation, items = store.items, catalog = store.catalog, work = store.preferences.workScope
        let task = Task.detached(priority: .userInitiated) { [customer] in
            try access.check()
            return try SOPProjects(items: items, catalog: catalog, work: work, customer: customer, inspecting: true)
        }
        let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                           onCancel: { task.cancel() })
        try Task.checkCancellation()
        try check()
        try access.check()
        try store.checkRevision(version)
        try batch?.check(result, zone: .current)
        return Resolution(owner: ObjectIdentifier(model), customer: customer, version: version, projects: result)
    }

    @discardableResult
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard !busy, !revoked else { return nil }
        busy = true
        issue = nil
        let task = Task { @MainActor in
            defer { busy = false; job = nil }
            do { try await operation() }
            catch {
                if !Task.isCancelled {
                    issue = (error as? Problem)?.message ?? ProjectTemplateBatch.Rule.invalid.message
                    PlanArchivePolicy.log.warning("Project template action stopped")
                }
            }
        }
        job = task
        return task
    }

    @discardableResult
    func load(_ entry: Entry, apply: @escaping @MainActor (String) -> Void) -> Task<Void, Never>? {
        perform { [self] in
            let source = try SOPSource(entry)
            try source.check(model)
            let home = model.files.home, access = SOPAccess(model, customer: customer)
            try await Task.detached {
                try access.check()
                try source.verifyDisk(home: home)
            }.value
            try Task.checkCancellation()
            try access.check()
            try source.check(model)
            try SOPPreview.checkAccess(model, permit: permit)
            guard source.body.utf8.count <= TaskPaperDocument.inputLimit else { throw MarkdownPolicy.limit }
            apply(source.body)
        }
    }

    @discardableResult
    func generate(ids: [String], pattern: String, name: String, start: Date) -> Task<Void, Never>? {
        perform { [self] in
            guard batch == nil else { throw ProjectTemplateBatch.Rule.invalid }
            let options = try await resolve().projects
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let task = Task.detached(priority: .userInitiated) { [calendar] in
                try ProjectTemplateBatch(directory: options, ids: ids, pattern: pattern, customer: name,
                                         start: start, calendar: calendar)
            }
            let value = try await withTaskCancellationHandler(operation: { try await task.value },
                                                              onCancel: { task.cancel() })
            try await value.check(resolve().projects, zone: .current)
            batch = value
            project = value.entries.first?.id
            selected = value.entries.first?.template.documents.first?.id
        }
    }

    @discardableResult
    func commit(_ id: UUID, linking: Bool, destination: Mount,
                confirming: Confirmation? = nil) -> Task<Void, Never>? {
        let version = confirming?.version ?? model.plans.generation
        let revision = confirming?.revision ?? model.writable.first { $0.id == destination.id }?.library.revision
        func verify() throws {
            guard library == destination.id, model.plans.generation == version,
                  fixedLibrary == nil || taskDestination == destination,
                  model.writable.contains(where: {
                      $0.library.revision == revision && $0.mount == destination &&
                          $0.mount.path.utf8.elementsEqual(destination.path.utf8)
                  }) else { throw ProjectTemplateBatch.Rule.invalid }
        }
        return perform { [self] in
            try verify()
            guard let output, output.id == id, let library, let page else { throw ProjectTemplateBatch.Rule.invalid }
            let resolved = try await resolve()
            try verify()
            guard self.output?.id == id, self.library == library else { throw ProjectTemplateBatch.Rule.invalid }
            if linking {
                guard let saved = notes[id]?.saved, notes[id]?.linked == false else {
                    throw ProjectTemplateBatch.Rule.invalid
                }
                // Other confirmed notes can advance both the library and plan.
                // Verify this exact saved copy again against the current scope.
                let note = try ProjectTemplateNote(model: model, customer: customer, project: page.project,
                                                   library: library, output: output, resolved: resolved)
                guard note.saved == saved else { throw ProjectTemplateBatch.Rule.invalid }
                notes[id] = note
                if !note.linked { try await note.link(model) }
            } else {
                guard notes[id]?.saved == nil else { throw ProjectTemplateBatch.Rule.invalid }
                let note = try ProjectTemplateNote(model: model, customer: customer, project: page.project,
                                                   library: library, output: output, resolved: resolved)
                if note.saved == nil { try await note.save(model) }
                fixedLibrary = destination
                notes[id] = note
            }
        }
    }
}
