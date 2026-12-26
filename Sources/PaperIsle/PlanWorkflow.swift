import AppKit
import Foundation
import IsleCore
import OSLog

enum PlanWorkflow {
    static let log = Logger(subsystem: Policy.subsystem, category: "plan-workflow")
    static let missing = Problem("来源库没有挂载或文档已移除。计划仍保存在本机。")
    static let duplicate = Problem("这条待办已经加入计划。")
    static let pastCompletion = Problem("实际完成时间不能晚于当前时间。")
    static let maxChoices = 120

    static func title(_ text: String) -> String {
        var name = ""
        let maxBytes = PlanPolicy.maxTitle * MemoryLayout<Unicode.Scalar>.size
        for part in text.prefix(PlanPolicy.maxTitle) {
            if part.isNewline || name.utf8.count + part.utf8.count > maxBytes { break }
            name.append(part == "\t" ? " " : part)
        }
        return name.clean
    }

    static func document(_ entry: Entry, anchor: Clipping? = nil) throws -> PlanItem {
        guard anchor == nil || (anchor?.key == entry.id && anchor?.modified == entry.doc.modified) else {
            throw ChecklistIndex.unavailable
        }
        let item = PlanItem(title: title(anchor?.quote ?? entry.doc.title),
                            planned: PlanPolicy.calendar.startOfDay(for: .now), key: entry.id,
                            libraryName: entry.libraryName, tags: try entry.doc.tags.map(PlanFacet.local), anchor: anchor)
        try item.validate()
        return item
    }

    static func checklist(_ row: ChecklistRow) throws -> PlanItem {
        let matches = try ChecklistParser.tasks(in: row.entry.doc.body).filter {
            $0.text == row.item.text && $0.heading == row.item.heading
        }
        guard matches.contains(where: { $0.lineNumber == row.item.lineNumber && $0.checked == row.item.checked }) else {
            throw ChecklistIndex.unavailable
        }
        let reference = PlanMarkdown(line: row.item.lineNumber, text: row.item.text, heading: row.item.heading,
                                     modified: row.entry.doc.modified, unique: matches.count == 1)
        let item = PlanItem(title: title(row.item.text), origin: .markdown, status: row.item.checked ? .done : .todo,
                            planned: PlanPolicy.calendar.startOfDay(for: .now), key: row.entry.id,
                            libraryName: row.entry.libraryName, tags: try row.entry.doc.tags.map(PlanFacet.local),
                            markdown: reference)
        try item.validate()
        return item
    }

    /// Re-resolve against the current body. An ambiguous match never redirects a
    /// user to some other unchecked item with the same name.
    static func checklistRow(_ reference: PlanMarkdown, in entry: Entry) throws -> ChecklistRow? {
        let matches = try ChecklistParser.tasks(in: entry.doc.body).filter {
            $0.text == reference.text && $0.heading == reference.heading
        }
        if reference.modified == entry.doc.modified,
           let row = matches.first(where: { $0.lineNumber == reference.line }) {
            return ChecklistRow(entry: entry, item: row)
        }
        guard reference.unique, matches.count == 1, let match = matches.first else { return nil }
        return ChecklistRow(entry: entry, item: match)
    }

    static func existing(_ seed: PlanItem, items: [PlanItem]) -> PlanItem? {
        guard let markdown = seed.markdown else { return nil }
        let rows = items.filter {
            $0.origin == .markdown && $0.key == seed.key &&
            $0.markdown?.text == markdown.text && $0.markdown?.heading == markdown.heading
        }
        if let exact = rows.first(where: { $0.markdown?.line == markdown.line && $0.markdown?.modified == markdown.modified }) {
            return exact
        }
        guard markdown.unique, rows.count == 1, let row = rows.first, row.markdown?.unique == true else { return nil }
        return row
    }

    static func updating(_ item: PlanItem, status: PlanStatus, now: Date = .now) throws -> PlanItem {
        guard item.origin != .omniFocus, !item.missing else { throw PlanArchivePolicy.remoteOnly }
        var next = item
        if next.status != status {
            next.completed = status == .done ? now : nil
            next.status = status
        }
        return next
    }

    static func facet(_ raw: String, among available: [PlanFacet]) throws -> PlanFacet {
        let text = raw.clean
        guard !text.isEmpty, raw.rangeOfCharacter(from: PlanPolicy.singleLine) == nil else {
            throw Problem("分类名称须为非空单行文字。")
        }
        let exact = available.filter { $0.fullName == text }
        let matches = exact.isEmpty ? available.filter { $0.name == text } : exact
        if matches.count > 1 { throw Problem("存在多个同名分类，请从列表选择完整路径。") }
        if let choice = matches.first { return choice }
        try PlanPolicy.checkInput(raw, "分类名称", limit: PlanPolicy.maxFacet)
        return try PlanFacet.local(text)
    }

    static func facets(_ items: [PlanItem], group: PlanGroup, catalogTags: [PlanFacet] = [],
                       catalogProjects: [PlanFacet] = []) -> [PlanFacet] {
        var seen = [String: PlanFacet]()
        // Choices come from live tasks and the current catalog. A retained
        // recovery copy may still carry an older path for the same ID.
        for item in items where !item.missing {
            if group == .project {
                if let project = item.project { seen[project.id] = project }
            } else if group == .tag {
                for tag in item.tags { seen[tag.id] = tag }
            }
        }
        // Local copies can still carry the path from before an OmniFocus rename.
        if group == .project {
            for project in catalogProjects { seen[project.id] = project }
        } else if group == .tag {
            for tag in catalogTags { seen[tag.id] = tag }
        }
        return seen.values.sorted {
            let order = $0.fullName.localizedStandardCompare($1.fullName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

}

extension Workspace {
    func openOmni(_ item: PlanItem) async throws {
        guard omniEnabled else { throw ExtensionPreferences.unavailable }
        guard let remote = item.remoteID, !item.missing,
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID) else {
            throw Problem("OmniFocus 或来源任务不可用。")
        }
        let url = try TaskLinkPolicy.remoteURL(remote)
        do { _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) }
        catch { throw Problem("当前无法打开 OmniFocus 任务。") }
    }

    func showPlans(seed: PlanItem? = nil, startToday: Bool = false, inspecting: Bool = false) {
        guard !inProgress, !startToday || (omniEnabled && seed == nil) else { return }
        switch panel {
        case .checklist, .none: break
        default: return
        }
        plans.reload()
        if inspecting {
            guard let seed, plans.issue == nil, plans.items.contains(seed) else {
                notify(MaterialPolicy.pending)
                return
            }
        }
        planner.inspectionID = inspecting ? seed?.id : nil
        panel = .planner(seed, startToday: startToday)
    }

    func planDocument(_ entry: Entry, anchor: Clipping? = nil) {
        guard isTaskSourceCurrent(entry) else { notify(ChecklistIndex.unavailable.message); return }
        do { showPlans(seed: try PlanWorkflow.document(entry, anchor: anchor)) }
        catch { notify(error.localizedDescription) }
    }

    func planChecklist(_ row: ChecklistRow) {
        guard isTaskSourceCurrent(row.entry) else { notify(ChecklistIndex.unavailable.message); return }
        do { showPlans(seed: try PlanWorkflow.checklist(row)) }
        catch { panel = nil; report(error) }
    }

    func revealPlan(_ item: PlanItem) throws {
        let supplemental = item.key == nil ? item.materials?.first : nil
        let selectedAnchor = item.anchor ?? supplemental?.anchor
        guard !inProgress, let key = item.key ?? supplemental?.key,
              let shelf = shelves.first(where: { $0.id == key.library }),
              let document = shelf.library.documents.first(where: { $0.id == key.document }) else {
            throw PlanWorkflow.missing
        }
        var target: ClippingTarget?
        if let anchor = selectedAnchor {
            target = try? ClippingTarget(anchor, in: shelves)
        } else if let markdown = item.markdown {
            let entry = Entry(library: shelf.library, mode: shelf.mode, doc: document)
            if let row = try PlanWorkflow.checklistRow(markdown, in: entry) {
                target = ClippingTarget(checklist: row)
            }
        }
        panel = nil
        navigate(key)
        clippingTarget = target
        if (item.markdown != nil || selectedAnchor != nil) && (target?.range.length ?? .zero) == .zero {
            notify(PlanPolicy.noQuote)
        }
    }
}
