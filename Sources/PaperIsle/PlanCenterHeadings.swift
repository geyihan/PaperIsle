import SwiftUI
import IsleCore

enum ProjectHeadingUI {
    static let title = "项目分节"
    static let none = ProjectHeadings.unassignedTitle
    static let create = "新建分节…"
    static let manage = "管理分节…"
    static let updated = "已更新本机项目分节。"
    static let symbol = "text.justify.left"
    static let selected = "checkmark"
    static let help = "在本机整理当前项目的任务，不修改来源、父子关系或排期。"
    static let boardSearch = "搜索任务、上级、项目或分节"
    static let quadrantSearch = "搜索任务、项目、分节或标签"
    static let lineLimit = 1
}

struct ProjectHeadingRequest: Identifiable {
    let id = UUID()
    let version: UUID
    let item: PlanItem?
    let project: PlanFacet
    let headings: [ProjectHeadings.Heading]
    let selected: UUID?
    let creating: Bool
}

/// Menus and the inspector capture the same revision and exact execution.
/// Metadata for unrelated projects is never offered as a destination.
struct ProjectHeadingAccess: Sendable {
    let headings: ProjectHeadings?
    let enabled: Bool
    let external: Bool
    let directory: ProjectHeadingDirectory
    let manage: @MainActor @Sendable (String) -> Void
    let open: @MainActor @Sendable (PlanItem, Bool) -> Void
    let assign: @MainActor @Sendable (PlanItem, UUID?) -> Void
}

private struct ProjectHeadingKey: EnvironmentKey {
    static let defaultValue: ProjectHeadingAccess? = nil
}

extension EnvironmentValues {
    var projectHeadingAccess: ProjectHeadingAccess? {
        get { self[ProjectHeadingKey.self] }
        set { self[ProjectHeadingKey.self] = newValue }
    }
}

struct ProjectHeadingMenu: View {
    @Environment(\.projectHeadingAccess) private var access
    let item: PlanItem
    var inspector = false

    var body: some View {
        if let access, let project = item.project, !item.missing, item.status.countsAsWork {
            let selected = access.headings?.heading(for: item)
            Menu {
                let headings = access.headings?.headings(in: project.id) ?? []
                if !headings.isEmpty {
                    choice(nil, selected: selected, access: access)
                    ForEach(headings) { heading in
                        choice(heading, selected: selected, access: access)
                    }
                    Divider()
                }
                Button(ProjectHeadingUI.create) { access.open(item, true) }
                if !headings.isEmpty {
                    Button(ProjectHeadingUI.manage) { access.open(item, false) }
                }
            } label: {
                if inspector {
                    Text(verbatim: selected?.title ?? ProjectHeadingUI.none)
                        .lineLimit(ProjectHeadingUI.lineLimit)
                } else {
                    Label(ProjectHeadingUI.title, systemImage: ProjectHeadingUI.symbol)
                }
            }
            .disabled(!access.enabled || !access.directory.permits(item, omniEnabled: access.external))
            .help(ProjectHeadingUI.help)
        }
    }

    private func choice(_ heading: ProjectHeadings.Heading?, selected: ProjectHeadings.Heading?,
                        access: ProjectHeadingAccess) -> some View {
        let active = heading?.id == selected?.id
        return Button { access.assign(item, heading?.id) } label: {
            let name = heading?.title ?? ProjectHeadingUI.none
            if active {
                Label { Text(verbatim: name) } icon: { Image(systemName: ProjectHeadingUI.selected) }
            } else {
                Text(verbatim: name)
            }
        }.disabled(active)
    }
}

struct ProjectHeadingCaption: View {
    @Environment(\.projectHeadingAccess) private var access
    let item: PlanItem

    var body: some View {
        if let heading = access?.headings?.heading(for: item) {
            Text(verbatim: heading.title).font(.caption.weight(.medium)).foregroundStyle(Ink.accent)
                .lineLimit(ProjectHeadingUI.lineLimit).help(heading.title)
        }
    }
}

extension PlanCenter {
    private var canEditHeading: Bool {
        canMutatePlanner && !importing && !writes.busy && !calendarSync.busy && !model.inProgress &&
            !inspector.protectsInput && inspector.pending == nil && pendingTimeCheck == nil &&
            store.issue == nil && dialog == nil && smartViewEditor == nil
    }

    var projectHeadingAccess: ProjectHeadingAccess {
        let version = store.generation
        return .init(headings: store.preferences.projectHeadings,
                     enabled: canEditHeading && headingRequest == nil,
                     external: model.omniEnabled && !sync.requiresRefresh,
                     directory: store.headingDirectory,
                     manage: { projectID in
            guard headingRequest == nil, canEditHeading else { return }
            do {
                let project = try store.headingProject(projectID, version: version,
                                                       omniEnabled: model.omniEnabled && !sync.requiresRefresh)
                let sections = store.preferences.projectHeadings?.headings(in: projectID) ?? []
                headingRequest = .init(version: version, item: nil, project: project, headings: sections,
                                       selected: nil, creating: sections.isEmpty)
            } catch { problem = error.localizedDescription }
        },
                     open: { item, creating in
            guard headingRequest == nil, canEditHeading, version == store.generation,
                  let project = item.project, store.items.contains(item) else {
                problem = PlanArchivePolicy.stale.message
                return
            }
            let catalog = store.preferences.projectHeadings
            headingRequest = .init(version: version, item: item, project: project,
                                   headings: catalog?.headings(in: project.id) ?? [],
                                   selected: catalog?.heading(for: item)?.id, creating: creating)
        }, assign: { item, heading in
            guard headingRequest == nil else { return }
            Task { @MainActor in
                do {
                    try await changeHeading(.assign(item.reviewIdentity, to: heading), item: item, version: version) {
                        guard headingRequest == nil else { throw PlanArchivePolicy.stale }
                    }
                } catch { problem = error.localizedDescription }
            }
        })
    }

    func headingEditor(_ request: ProjectHeadingRequest) -> some View {
        ProjectHeadingEditor(projectName: request.project.fullName, taskTitle: request.item?.title,
                             headings: request.headings, selected: request.selected,
                             member: request.item?.reviewIdentity, startCreating: request.creating) { submission in
            @MainActor func validate() throws {
                try submission.validate()
                guard headingRequest?.id == request.id, canEditHeading else { throw PlanArchivePolicy.stale }
            }
            try validate()
            if let item = request.item {
                try await changeHeading(submission.edit, item: item, version: request.version,
                                        verifyBeforeCommit: validate)
            } else {
                let enabled = model.omniEnabled && !sync.requiresRefresh
                try await store.editHeadingFromUI(submission.edit, in: request.project.id, version: request.version,
                                                  omniEnabled: enabled) {
                    try validate()
                    guard enabled == (model.omniEnabled && !sync.requiresRefresh) else { throw PlanArchivePolicy.stale }
                }
                didChangeHeading()
            }
        }.paperTint()
    }

    private func changeHeading(_ edit: ProjectHeadings.Edit, item: PlanItem, version: UUID,
                               verifyBeforeCommit: @MainActor () throws -> Void) async throws {
        let enabled = model.omniEnabled
        @MainActor func validate() throws {
            guard canEditHeading, enabled == model.omniEnabled,
                  item.origin != .omniFocus || (enabled && !sync.requiresRefresh) else { throw PlanArchivePolicy.stale }
            try verifyBeforeCommit()
        }
        try validate()
        try await store.editHeadingFromUI(edit, for: item, version: version, omniEnabled: enabled,
                                          verifyBeforeCommit: validate)
        didChangeHeading()
    }

    private func didChangeHeading() {
        clearFeedback()
        feedback = ProjectHeadingUI.updated
    }
}
