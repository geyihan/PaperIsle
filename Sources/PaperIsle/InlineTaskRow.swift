import SwiftUI
import IsleCore

enum InlinePlanUI {
    static let detail = "详细新建…"
    static let shortcuts = "回车继续同级    Tab 缩进    ⇧Tab 上移    ⌘回车完成"
    static let cancel = "取消本行"
    static let leave = "Esc 取消本行"
    static let preparing = "正在准备输入行…"
    static let writing = "正在写入并核对 OmniFocus…"
    static let saving = "正在保存任务…"
    static let noNext = "当前任务已保存，无法继续新建。"
    static let project = "list.bullet"
    static let compactIndent: CGFloat = 6
    static let compactLevels = 2
}

@MainActor
final class InlineTaskEntry: ObservableObject, Identifiable {
    let id = UUID()
    let anchor: UUID?
    let day: Date?
    @Published var draft: InlineTaskDraft
    @Published var busy = false
    @Published var issue: String?
    @Published var focus = UUID()

    init(_ draft: InlineTaskDraft) {
        anchor = draft.anchor
        day = draft.day
        self.draft = draft
    }

    func change(_ update: (inout InlineTaskDraft) throws -> Void) {
        guard !busy else { return }
        do {
            try update(&draft)
            issue = nil
        } catch { issue = error.localizedDescription }
        focus = UUID()
    }
}

struct InlineTaskAccess {
    let entry: InlineTaskEntry
    let submit: @MainActor (InlineTaskEntry, Bool) -> Void
    let cancel: @MainActor (InlineTaskEntry) -> Void
}

private struct InlineAccessKey: EnvironmentKey {
    static let defaultValue: InlineTaskAccess? = nil
}

extension EnvironmentValues {
    var inlineTask: InlineTaskAccess? {
        get { self[InlineAccessKey.self] }
        set { self[InlineAccessKey.self] = newValue }
    }
}

/// Only the active row observes keystrokes. The owning list keeps its identity,
/// scroll position and disclosure state while the field changes level.
struct InlineTaskRow: View {
    private typealias UI = InlinePlanUI
    private typealias Outline = PlanCalendarLayout.Outline
    let access: InlineTaskAccess
    @ObservedObject private var entry: InlineTaskEntry
    let depth: Int
    let compact: Bool
    let step: CGFloat
    let previous: PlanItem?
    @UIState private var picking = false
    @UIState private var ignoredDateText: String?

    init(_ access: InlineTaskAccess, depth: Int = .zero, compact: Bool = false,
         step: CGFloat = Outline.indent, previous: PlanItem? = nil) {
        self.access = access
        entry = access.entry
        self.depth = depth
        self.compact = compact
        self.step = step
        self.previous = previous
    }

    private var draft: InlineTaskDraft { entry.draft }

    private var destination: AnyView? {
        guard draft.editableProject || draft.canSwitch else { return nil }
        return AnyView(Group {
            if compact {
                VStack(alignment: .leading, spacing: MistLayout.compact) { choices }
            } else {
                HStack(spacing: MistLayout.interval) { choices }
            }
        })
    }

    @ViewBuilder private var choices: some View {
        if draft.canSwitch {
            Menu {
                ForEach([PlanOrigin.local, .omniFocus]) { value in
                    Button(value.label) {
                        if value != draft.origin { entry.change { try $0.switchOrigin() } }
                    }
                }
            } label: { Text(draft.origin.label).lineLimit(PlanOutlineUI.lines) }
            .menuStyle(.borderlessButton).fixedSize(horizontal: !compact, vertical: true)
            .help(PlanCreationUI.shared)
        }
        if draft.editableProject {
            Button { picking = true } label: {
                Label(draft.projectLabel, systemImage: UI.project).lineLimit(PlanOutlineUI.lines)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain).help(draft.projectLabel).foregroundStyle(Ink.accent)
            .popover(isPresented: $picking) {
                OmniFacetPopover(options: draft.projects, selected: Binding(get: {
                    draft.projectID.map { [$0] } ?? []
                }, set: { ids in entry.change { try $0.chooseProject(ids.first) } }),
                    single: true, limit: TaskFacetSelection.projectLimit, close: { picking = false },
                    labels: draft.useOmni ? draft.external?.projectLabels ?? [:] : [:], requireProject: draft.required)
            }
        } else {
            Text(verbatim: draft.projectLabel).lineLimit(PlanOutlineUI.lines).truncationMode(.middle)
        }
    }

    private var parsedDate: NaturalDateMatch? {
        guard ignoredDateText != entry.draft.title else { return nil }
        return NaturalDateParser.parse(entry.draft.title)
    }

    private func applyNaturalDateIfActive() {
        guard let match = parsedDate, match.hasStructuredFields else { return }
        entry.draft.title = match.cleanedTitle
        if let day = match.plannedDay { entry.draft.planned = day }
        if let clock = match.plannedClock {
            if entry.draft.planned == nil { entry.draft.planned = PlanPolicy.calendar.startOfDay(for: .now) }
            entry.draft.plannedClock = clock
        }
        if let est = match.estimatedMinutes { entry.draft.estimatedMinutes = est }
    }

    var body: some View {
        let level = min(draft.displayedDepth(below: depth), compact ? UI.compactLevels : Outline.levels)
        let label = draft.parent.map { PlanOutlineUI.parent + PlanPolicy.separator + $0.title } ?? draft.projectLabel
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            InlineTaskField(token: entry.focus, title: $entry.draft.title, note: $entry.draft.note,
                            planned: $entry.draft.planned, due: $entry.draft.due, tagIDs: $entry.draft.tagIDs,
                            tags: draft.tags, origin: draft.origin, context: label,
                            canIndent: draft.canIndent || draft.permitsPrevious(previous), canOutdent: draft.canOutdent,
                            busy: entry.busy, issue: entry.issue,
                            submit: { more in
                                applyNaturalDateIfActive()
                                access.submit(entry, more)
                            },
                            indent: { entry.change { try $0.move(inward: true, previous: previous) } },
                            outdent: { entry.change { try $0.move(inward: false) } },
                            cancel: { access.cancel(entry) }, compact: compact, destination: destination)
            if let match = parsedDate {
                HStack(spacing: MistLayout.gap) {
                    if match.ambiguous {
                        Image(systemName: "questionmark.circle").foregroundStyle(Ink.secondary)
                        Text("检测到多处日期（\(match.matchedFragments.joined(separator: "、"))），将按普通文字保留")
                            .foregroundStyle(Ink.secondary)
                    } else {
                        Image(systemName: "calendar.badge.plus").foregroundStyle(Ink.accent)
                        Text("识别为 \(match.summary())").foregroundStyle(Ink.primary)
                        Button("立即填入") { applyNaturalDateIfActive() }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent)
                        Button("保留为普通文字") { ignoredDateText = entry.draft.title }
                            .buttonStyle(.plain).foregroundStyle(Ink.secondary)
                    }
                }
                .font(.caption)
                .padding(.horizontal, MistLayout.gap)
                .padding(.vertical, 3)
                .background(Ink.selected.opacity(0.45), in: Capsule())
            }
        }
        .padding(.leading, CGFloat(level) * (compact ? UI.compactIndent : step))
        .padding(.vertical, MistLayout.verticalInset)
        .id(entry.id)
    }
}

struct InlineTaskBar: View {
    private typealias UI = InlinePlanUI
    @ObservedObject var entry: InlineTaskEntry
    let cancel: (InlineTaskEntry) -> Void

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            if entry.busy {
                ProgressView().controlSize(.small)
                Text(entry.draft.useOmni ? UI.writing : UI.saving)
            } else {
                Text(entry.draft.origin.label).fontWeight(.medium)
                Image(systemName: UI.project)
                Text(verbatim: entry.draft.projectLabel).lineLimit(PlanOutlineUI.lines).truncationMode(.middle)
                Spacer(minLength: MistLayout.gap)
                Text(UI.shortcuts).foregroundStyle(Ink.secondary).fixedSize()
                Button(UI.cancel) { cancel(entry) }.keyboardShortcut(.cancelAction).help(UI.leave)
            }
        }
        .font(.callout)
        .padding(.horizontal, PlannerLayout.margin).frame(height: PlannerLayout.footer)
    }
}
