import SwiftUI
import IsleCore

/// The directory needs its own grant before there is a generated briefing.
/// Only offer descendants of the selected, visible branch.
struct BriefingViewDirectory: Sendable {
    struct Request: Equatable {
        let revision: UUID
        let folder: String?
    }

    let id = UUID()
    let request: Request
    let stamp: MaterialReviewStamp
    let permit: OmniAutomation.Permit
    let index: OmniFolderIndex
    let projects: [PlanFacet]
    let projectLabels: [String: String]
    let projectIDs: Set<String>?

    func allows(_ customer: OmniCustomerScope?) -> Bool {
        guard let customer, request.folder == customer.folderID, let projectIDs else { return false }
        if let id = customer.projectID, !projectIDs.contains(id) { return false }
        if let id = customer.tagID, index.tagLabel(id) == nil { return false }
        return true
    }

    @MainActor func current(_ model: Workspace) -> Bool {
        stamp.ready && stamp.enabled && stamp == MaterialReviewStamp(model, customer: nil) &&
            permit.current && permit.identity == model.omniRefresh.permit.identity
    }

    @MainActor static func load(_ model: Workspace, request: Request, previous: Self?) async throws -> Self {
        try BriefingSession.checkAccess(model)
        guard let catalog = model.plans.catalog else { throw OmniFolderIndex.unavailable }
        let work = model.plans.preferences.workScope
        let stamp = MaterialReviewStamp(model, customer: nil)
        let permit = model.omniRefresh.permit
        let known = previous?.current(model) == true ? previous?.index : nil
        let checkPlans = model.plans.reviewRevisionCheck()
        let value = try await MaterialReviewPage.background {
            try checkPlans()
            let index = try known ?? OmniFolderIndex(catalog: catalog, work: work.resolve(catalog: catalog))
            let ids = try request.folder.flatMap { try index.projectIDs(in: $0) }
            let projects = ids.map { branch in index.projects.filter { branch.contains($0.id) } } ?? []
            try checkPlans()
            return Self(request: request, stamp: stamp, permit: permit, index: index,
                        projects: projects, projectLabels: index.projectNames.filter { ids?.contains($0.key) == true },
                        projectIDs: ids)
        }
        guard value.current(model) else { throw PlanArchivePolicy.stale }
        try BriefingSession.checkAccess(model)
        return value
    }

    @MainActor func monitor(_ model: Workspace) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [plans = model.plans] in try await plans.monitorRevision(stamp.version) }
            group.addTask { [files = model.files] in try await stamp.monitorAccess(files) }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}

struct BriefingViewFilters: View {
    typealias UI = BriefingUI
    let directory: BriefingViewDirectory
    @Binding var input: BriefingViewInput
    let meeting: Meeting?

    var body: some View {
        let index = directory.index
        let disabled = directory.projectIDs == nil
        Grid(alignment: .leading, horizontalSpacing: MeetingUI.gap, verticalSpacing: MistLayout.interval) {
            GridRow {
                Text(UI.customer)
                CustomerPicker(name: UI.customer, empty: CustomerUI.choose, choices: index.folders,
                               labels: index.folderNames, selection: Binding(get: { input.customer?.folderID },
                                   set: { input.selectFolder($0) }))
            }
            GridRow {
                Text(PlanGroup.project.label)
                CustomerPicker(name: PlanGroup.project.label, empty: CustomerUI.all, choices: directory.projects,
                               labels: directory.projectLabels, selection: Binding(get: { input.customer?.projectID },
                                   set: { input.customer?.projectID = $0 })).disabled(disabled)
            }
            if input.customer?.tagID != nil {
                GridRow {
                    Text(PlanGroup.tag.label)
                    CustomerPicker(name: PlanGroup.tag.label, empty: CustomerUI.tags, choices: index.tags,
                                   labels: index.tagNames, selection: Binding(get: { input.customer?.tagID },
                                       set: { input.customer?.tagID = $0 })).disabled(disabled)
                }
            }
            GridRow {
                Text(CustomerUI.sources)
                Picker(CustomerUI.sources, selection: Binding(get: { input.customer?.sources ?? .omni },
                    set: { input.customer?.sources = $0 })) {
                    ForEach(CustomerSources.allCases) { source in Text(source.label).tag(source) }
                }.labelsHidden().pickerStyle(.segmented).disabled(disabled)
            }
            GridRow {
                Text(UI.since)
                DatePicker(UI.since, selection: $input.since,
                           in: PlanPolicy.earliest...max(PlanPolicy.earliest, min(.now, PlanPolicy.latest)),
                           displayedComponents: .date).labelsHidden()
            }
        }
        if index.folders.isEmpty { Text(CustomerUI.scopedEmpty).foregroundStyle(.secondary) }
        else if input.customer != nil && !directory.allows(input.customer) {
            Text(CustomerUI.outOfScope).foregroundStyle(.red)
        }
        if let meeting {
            Text(verbatim: UI.meeting(meeting)).fixedSize(horizontal: false, vertical: true)
        }
        Toggle(UI.includeNotes, isOn: $input.includeNotes)
        Toggle(UI.includeMaterials, isOn: $input.includeMaterials)
    }
}
