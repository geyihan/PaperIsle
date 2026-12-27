import SwiftUI
import IsleCore
import OSLog

/// Keep the work directory available for recovery even when the selected
/// customer disappears. A missing branch must never mean all projects.
struct MeetingProjectChoices: Sendable {
    let directory: OmniFolderIndex
    let customerAvailable: Bool
    let customers: [PlanFacet]
    var allowsPlanned: Bool { catalog.capabilities?.planned != false }
    let projects: [PlanFacet]
    let projectLabels: [String: String]
    let tags: [PlanFacet]
    private let catalog: OmniCatalog
    private let tagIDs: Set<String>

    init(catalog: OmniCatalog, work: PlanWorkScope, customerID: String?) throws {
        if let customerID, !SOPRun.validID(customerID) { throw PlanPolicy.invalid }
        let scope = try MeetingTaskScope(catalog: catalog, work: work)
        guard let directory = scope.directory else { throw OmniFolderIndex.unavailable }
        self.directory = directory
        self.catalog = catalog
        customers = directory.folders.filter { SOPRun.validID($0.id) }
        let eligible = try MeetingProjectOptions.projects(catalog: catalog, scope: scope)
        if let customerID {
            let branch = try directory.projectIDs(in: customerID)
            customerAvailable = branch != nil
            projects = eligible.filter { branch?.contains($0.id) == true }
        } else {
            customerAvailable = true
            projects = eligible
        }
        // Confirmation numbers duplicate paths across the whole catalog.
        // Use the same ordinals, exposing only rows in the selected branch.
        if work.active {
            let labels = try PlanProjectLabels(projects: catalog.projectFacets(), display: .full)
            projectLabels = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, labels.fullLabel(for: $0)) })
        } else {
            projectLabels = directory.projectNames
        }
        tags = try MeetingProjectOptions.tags(catalog: catalog)
        tagIDs = Set(tags.map(\.id))
    }

    func includesProject(_ id: String?) -> Bool {
        guard let id, SOPRun.validID(id) else { return false }
        return projects.contains { $0.id == id }
    }

    func acceptsTags(_ ids: [String]) -> Bool {
        if ids.isEmpty { return true }
        guard ids.count <= MeetingProjectOptions.tagLimit,
              ids.allSatisfy({ SOPRun.validID($0) && tagIDs.contains($0) }) else { return false }
        return (try? catalog.checkTagSelection(ids)) != nil
    }

    func selectingTags(_ ids: [String], replacing previous: [String]) -> [String] {
        guard !ids.isEmpty else { return [] }
        guard ids.count <= MeetingProjectOptions.tagLimit, ids.allSatisfy(SOPRun.validID),
              Set(ids).count == ids.count else { return previous }
        // A newly selected sibling can replace a valid tag in an exclusive
        // group. Only an explicit removal may discard a stale tag.
        if !acceptsTags(previous), !Set(ids).isSubset(of: previous) { return previous }
        let next = catalog.selectingTag(ids, replacing: previous)
        return acceptsTags(next) ? next : previous
    }
}

private enum MeetingProjectFieldUI {
    static let customer = "客户", all = "工作范围内全部客户"
    static let reset = "清除项目设置", estimate = "预计时长", presets = "常用时长", none = "未设置"
    static let empty = "当前范围没有可选的活动非重复项目。"
    static let unavailable = "项目目录不可用，请核对工作范围并刷新 OmniFocus。"
    static let stale = "所选项目已失效或不在当前客户范围内，请重新选择。"
    static let tags = "标签不可用或存在互斥冲突，请清除后重选。"
    static let unsupported = "当前 OmniFocus 数据库不支持计划日期。"
    static let invalid = "数值超出范围，请关闭后重新设置。"
}

struct MeetingProjectFields: View {
    private typealias UI = MeetingProjectFieldUI
    private struct Input: Hashable {
        let generation: UUID
        let customerID: String?
        let available: Bool
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Binding private var options: MeetingProjectOptions
    @UIState private var loaded: (input: Input, choices: MeetingProjectChoices?)?

    init(model: Workspace, options: Binding<MeetingProjectOptions>) {
        self.model = model
        plans = model.plans
        sync = model.omniRefresh
        _options = options
    }

    private var input: Input {
        Input(generation: plans.generation, customerID: options.customerID,
              available: model.companionEnabled && plans.issue == nil && plans.catalog != nil && !sync.requiresRefresh)
    }

    var body: some View {
        let request = input
        VStack(alignment: .leading, spacing: MeetingUI.small) {
            if !request.available {
                Text(UI.unavailable).foregroundStyle(.secondary)
            } else if let loaded, loaded.input == request {
                if let choices = loaded.choices {
                    fields(choices, request: request).id(request)
                } else { warning(UI.unavailable) }
            } else { ProgressView(CustomerUI.loading).controlSize(.small) }
            if options.customerID != nil || options.projectID != nil {
                Button(UI.reset) { options = MeetingProjectOptions() }
            }
        }
        .font(.callout)
        .task(id: request) { await load(request) }
    }

    private func load(_ request: Input) async {
        loaded = nil
        guard request.available, request == input, let catalog = plans.catalog else { return }
        let work = plans.preferences.workScope
        let worker = Task.detached(priority: .userInitiated) {
            try MeetingProjectChoices(catalog: catalog, work: work, customerID: request.customerID)
        }
        do {
            let choices = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == input else { return }
            loaded = (request, choices)
            MeetingPolicy.log.debug("Verified meeting project choices")
        } catch {
            guard !Task.isCancelled, request == input else { return }
            loaded = (request, nil)
            MeetingPolicy.log.warning("Meeting project directory rejected")
        }
    }

    @ViewBuilder private func fields(_ choices: MeetingProjectChoices, request: Input) -> some View {
        field(UI.customer) {
            CustomerPicker(name: UI.customer, empty: UI.all, choices: choices.customers,
                           labels: choices.directory.folderNames, selection: Binding(get: { options.customerID }, set: { id in
                guard request == input, id.map({ SOPRun.validID($0) && choices.directory.folderNames[$0] != nil }) ?? true
                else { return }
                options.customerID = id
            }))
        }
        if !choices.customerAvailable { warning(CustomerUI.outOfScope) }
        else if choices.projects.isEmpty { Text(UI.empty).foregroundStyle(.secondary) }
        else {
            field(PlanGroup.project.label) {
                OmniFacetPicker(options: choices.projects, selected: Binding(get: {
                    options.projectID.map { [$0] } ?? []
                }, set: { ids in
                    guard request == input, ids.count == TaskFacetSelection.projectLimit,
                          choices.includesProject(ids.first) else { return }
                    options.projectID = ids.first
                }), kind: .project, limit: TaskFacetSelection.projectLimit, requireProject: true,
                   projectLabels: choices.projectLabels)
            }
        }
        if choices.includesProject(options.projectID) {
            field(PlanGroup.tag.label) {
                OmniFacetPicker(options: choices.tags, selected: Binding(get: { options.tagIDs }, set: { ids in
                    guard request == input, choices.includesProject(options.projectID) else { return }
                    options.tagIDs = choices.selectingTags(ids, replacing: options.tagIDs)
                }), kind: .tag, limit: MeetingProjectOptions.tagLimit)
            }
            if !choices.acceptsTags(options.tagIDs) { warning(UI.tags) }
            date(.planned, $options.planned).disabled(!choices.allowsPlanned && options.planned == nil)
            if !choices.allowsPlanned { warning(UI.unsupported) }
            date(.due, $options.due)
            if let planned = options.planned, PlanDeadline.conflicts(day: planned, due: options.due) {
                warning(PlanDeadline.exceeded.message)
            }
            estimate
        } else if options.projectID != nil { warning(UI.stale) }
    }

    private func field<Content: View>(_ name: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: MeetingUI.small) {
            Text(name).foregroundStyle(.secondary).frame(width: TaskPanelLayout.fieldLabel, alignment: .leading)
            content()
        }
        .frame(maxWidth: .infinity, minHeight: TaskPanelLayout.rowHeight, alignment: .leading)
    }

    private func warning(_ message: String) -> some View {
        Text(verbatim: message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
    }

    private func date(_ anchor: OmniRepeatRule.Anchor, _ value: Binding<Date?>) -> some View {
        field(anchor.label) {
            Toggle(anchor.label, isOn: Binding(get: { value.wrappedValue != nil }, set: { enabled in
                let now = PlanPolicy.calendar.dateInterval(of: .minute, for: .now)?.start ?? .now
                value.wrappedValue = enabled ? (anchor == .planned ? now : TaskPanelLayout.defaultDue) : nil
            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
            if let date = value.wrappedValue {
                if (try? PlanPolicy.validateDate(date)) != nil {
                    DatePicker(anchor.label, selection: Binding(get: { value.wrappedValue ?? date }, set: { next in
                        guard value.wrappedValue != nil, (try? PlanPolicy.validateDate(next)) != nil else { return }
                        value.wrappedValue = next
                    }), in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden().controlSize(.small)
                } else { warning(UI.invalid) }
            } else { Text(UI.none).foregroundStyle(.secondary) }
        }
    }

    private var estimate: some View {
        field(UI.estimate) {
            Toggle(UI.estimate, isOn: Binding(get: { options.estimatedMinutes != nil }, set: { enabled in
                options.estimatedMinutes = enabled ? plans.preferences.effectiveCapacity.defaultBlockMinutes : nil
            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
            if let minutes = options.estimatedMinutes {
                if PlanCapacitySettings.estimatedRange.contains(minutes) {
                    Stepper(value: Binding(get: { options.estimatedMinutes ?? minutes }, set: { next in
                        guard options.estimatedMinutes != nil, PlanCapacitySettings.estimatedRange.contains(next) else { return }
                        options.estimatedMinutes = next
                    }), in: PlanCapacitySettings.estimatedRange) {
                        Text(PlanTimeModel.formatMinutes(minutes)).monospacedDigit()
                    }
                    Menu(UI.presets) {
                        ForEach(PlanCapacitySettings.blockChoices, id: \.self) { value in
                            Button(PlanTimeModel.formatMinutes(value)) { options.estimatedMinutes = value }
                        }
                    }.fixedSize()
                } else { warning(UI.invalid) }
            } else { Text(UI.none).foregroundStyle(.secondary) }
        }
    }
}
