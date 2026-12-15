import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct PlanWorkflowTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let mountedName = "测试挂载目录"
    private let phrase = "核对𠮷字的显示"
    private let work = PlanFacet(id: "work", path: ["工作", "评审"])
    private let personal = PlanFacet(id: "personal", path: ["个人", "评审"])
    private let first = PlanFacet(id: "tag_one", path: ["开发", "重点"])
    private let second = PlanFacet(id: "tag_two", path: ["运维", "重点"])

    private enum Recovery {
        static let task = "失联副本", remote = "retained", renamed = "renamed"
    }

    private func entry(_ body: String, replacing previous: Entry? = nil) -> Entry {
        var doc = previous?.doc ?? Document(title: "校对", body: body, modified: now, tags: ["排版", "印刷"])
        doc.body = body
        if previous != nil { doc.modified.addTimeInterval(1) }
        let root = FileManager.default.temporaryDirectory.appending(path: mountedName, directoryHint: .isDirectory)
        let library = Library(id: previous?.library.id ?? UUID(), name: "原始库名", revision: UUID(),
                              root: root, documents: [doc])
        return Entry(library: library, mode: .readOnly, doc: doc)
    }

    private func shelf(_ entry: Entry) -> Shelf { Shelf(library: entry.library, mode: entry.mode) }

    private func checklist(_ source: Entry) throws -> ChecklistRow {
        let task = try #require(ChecklistParser.tasks(in: source.doc.body).first)
        return ChecklistRow(entry: source, item: task)
    }

    @Test func readOnlyDocumentProducesLocalPlanWithoutChangingItsSource() throws {
        let source = entry(phrase)
        let first = try PlanWorkflow.document(source)
        let second = try PlanWorkflow.document(source)
        #expect(first.origin == .local && first.title == source.doc.title && first.key == source.id)
        #expect(first.libraryName == mountedName && first.tags.map(\.name) == source.doc.tags)
        #expect(first.tags == second.tags && first.id != second.id)
        #expect(first.planned != nil && first.original == nil && first.anchor == nil)
        #expect(first.status == .todo && first.completed == nil && first.remoteID == nil)
        #expect(PlanWorkflow.existing(first, items: [second]) == nil)
        let done = try PlanWorkflow.updating(first, status: .done, now: now)
        #expect(done.completed == now && first.completed == nil)
        #expect(source.doc.body == phrase && source.doc.modified == now && !source.mode.writable)
    }

    @Test func anchorMustMatchSourceAndRevisionAndCanOnlyRelocateToUniqueText() throws {
        let source = entry("## 标题\n\n\(phrase)\n\n下一行")
        let page = ReadingPage(entry: source, sourceID: nil)
        let range = (page.text as NSString).range(of: phrase)
        let anchor = try ClippingAnchor.capture(entry: source, page: page, selection: range)
        let seed = try PlanWorkflow.document(source, anchor: anchor)
        let stored = try #require(seed.anchor)
        #expect(seed.title == phrase && seed.key == source.id && stored == anchor)
        #expect(try ClippingTarget(stored, in: [shelf(source)]).range == range)
        let shifted = entry("新增说明\n\n\(phrase)", replacing: source)
        #expect(throws: Problem.self) { try PlanWorkflow.document(shifted, anchor: anchor) }
        #expect(throws: Problem.self) { try PlanWorkflow.document(entry(phrase), anchor: anchor) }
        let position = try ClippingTarget(stored, in: [shelf(shifted)])
        let expected = (ReadingPage(entry: shifted, sourceID: nil).text as NSString).range(of: phrase)
        #expect(position.range == expected && position.revision.key == source.id)
        for text in ["已删除", phrase + "\n\n" + phrase] {
            let changed = entry(text, replacing: source)
            #expect(throws: Problem.self) { try ClippingTarget(stored, in: [shelf(changed)]) }
        }
        #expect(throws: Problem.self) { try ClippingTarget(stored, in: []) }
    }

    @Test func markdownPlanRetainsHeadingIdentityAndDoesNotInventACompletionTime() throws {
        let body = "## 验收\n- [x] \(phrase)"
        let source = entry(body)
        let row = try checklist(source)
        let item = try PlanWorkflow.checklist(row)
        let reference = try #require(item.markdown)
        #expect(item.origin == .markdown && item.status == .done && item.completed == nil)
        #expect(item.key == source.id && item.libraryName == mountedName)
        #expect(reference.text == phrase && reference.heading == "验收" && reference.line == row.item.lineNumber)
        #expect(reference.modified == source.doc.modified && reference.unique)
        #expect(try PlanForm(item, choices: []).checked(now: now).completed == nil)
        let same = try PlanWorkflow.checklist(row)
        #expect(PlanWorkflow.existing(same, items: [item]) == item)
        let copy = try PlanWorkflow.checklist(checklist(entry(body)))
        #expect(PlanWorkflow.existing(copy, items: [item]) == nil)
        let reopened = try PlanWorkflow.updating(item, status: .doing, now: now)
        #expect(reopened.status == .doing && reopened.completed == nil && reopened.markdown == reference)
        #expect(row.entry.doc.body == body)
    }

    @Test func markdownJumpFindsUniqueMovedRowAndRejectsMissingOrAmbiguousMatches() throws {
        let source = entry("## 验收\n- [ ] \(phrase)")
        let seed = try PlanWorkflow.checklist(checklist(source))
        let ref = try #require(seed.markdown)
        let moved = entry("新增段落\n## 验收\n- [x] \(phrase)\n## 其他\n- [ ] \(phrase)", replacing: source)
        let resolved = try PlanWorkflow.checklistRow(ref, in: moved)
        let current = try #require(resolved)
        #expect(current.item.lineNumber != ref.line && current.item.checked)
        let fresh = try PlanWorkflow.checklist(current)
        #expect(fresh.markdown?.modified == moved.doc.modified && fresh.markdown?.unique == true)
        #expect(PlanWorkflow.existing(fresh, items: [seed]) == seed)
        var competing = seed
        competing.id = UUID()
        #expect(PlanWorkflow.existing(fresh, items: [seed, competing]) == nil)
        let target = ClippingTarget(checklist: current)
        let rendered = ReadingPage(entry: moved, sourceID: nil).text as NSString
        #expect(target.range.length > 0 && rendered.substring(with: target.range).contains(phrase))
        let invalid = [
            "## 验收\n已删除",
            "## 不同章节\n- [ ] \(phrase)",
            "## 验收\n- [x] \(phrase)\n- [ ] \(phrase)",
            "## 验收\n新增段落\n- [ ] \(phrase)\n- [x] \(phrase)",
            "## 验收\n~~~\n- [ ] \(phrase)\n~~~"
        ]
        for body in invalid {
            #expect(try PlanWorkflow.checklistRow(ref, in: entry(body, replacing: source)) == nil)
        }
    }

    @Test func equalMarkdownLinesUseTheirPositionsOnlyInTheSameRevision() throws {
        let body = "## 验收\n- [ ] \(phrase)\n- [x] \(phrase)"
        let source = entry(body)
        let tasks = try ChecklistParser.tasks(in: body)
        let lastTask = try #require(tasks.last)
        let seed = try PlanWorkflow.checklist(ChecklistRow(entry: source, item: lastTask))
        let ref = try #require(seed.markdown)
        #expect(!ref.unique && ref.modified == source.doc.modified)
        let resolved = try PlanWorkflow.checklistRow(ref, in: source)
        #expect(resolved?.item.lineNumber == lastTask.lineNumber && resolved?.item.checked == true)
        let earlier = try PlanWorkflow.checklist(checklist(source))
        #expect(PlanWorkflow.existing(earlier, items: [seed]) == nil)
        let revised = entry("## 验收\n- [x] \(phrase)\n- [ ] \(phrase)", replacing: source)
        #expect(try PlanWorkflow.checklistRow(ref, in: revised) == nil)
        let shifted = entry("备注\n\n## 验收\n- [ ] \(phrase)", replacing: source)
        let moved = try PlanWorkflow.checklist(checklist(shifted))
        #expect(moved.markdown?.unique == true)
        #expect(PlanWorkflow.existing(moved, items: [seed]) == nil)
    }

    @Test func changingStatusSetsActualTimeOnlyOnTransitionAndFormRejectsFutureValues() throws {
        let task = PlanItem(title: "修改标题", planned: now)
        let completed = try PlanWorkflow.updating(task, status: .done, now: now)
        let later = now.addingTimeInterval(60)
        #expect(completed.status == .done && completed.completed == now)
        #expect(try PlanWorkflow.updating(completed, status: .done, now: later).completed == now)
        for value in [PlanStatus.todo, .doing, .cancelled] {
            let changed = try PlanWorkflow.updating(completed, status: value, now: later)
            #expect(changed.status == value && changed.completed == nil)
        }
        var form = PlanForm(completed, choices: [])
        form.item.completed = later
        #expect(throws: Problem.self) { try form.checked(now: now) }
        form.item.completed = now.addingTimeInterval(-60)
        form.item.title = "  已校对  "
        let fixed = try form.checked(now: now)
        #expect(fixed.title == "已校对" && fixed.completed == form.item.completed)
        for invalid in ["", " ", "中\n间", String(repeating: "中", count: PlanPolicy.maxTitle + 1)] {
            form.item.title = invalid
            #expect(throws: Problem.self) { try form.checked(now: now) }
        }
    }

    @Test func singleLineLimitsApplyBeforeTrimmingWhitespace() throws {
        let width = MemoryLayout<Unicode.Scalar>.size
        let titlePadding = String(repeating: " ", count: PlanPolicy.maxTitle * width)
        let projectLimit = PlanPolicy.maxDepth * (PlanPolicy.maxFacet + PlanPolicy.separator.utf8.count) * width
        let projectPadding = String(repeating: " ", count: projectLimit + 1)
        var form = PlanForm(PlanItem(title: "任务", project: work), choices: [])
        for invalid in ["\n任务", "任务\r", titlePadding + "任务"] {
            form.item.title = invalid
            #expect(throws: Problem.self) { try form.checked(now: now) }
        }
        form.item.title = "  有效任务  "
        for invalid in ["\n", "项目\n", "\r\n项目", projectPadding, projectPadding + "项目"] {
            form.project = invalid
            #expect(throws: Problem.self) { try form.checked(now: now) }
        }
        form.project = "  新项目  "
        let checked = try form.checked(now: now)
        #expect(checked.title == "有效任务" && checked.project?.name == "新项目")
        form.project = ""
        #expect(try form.checked(now: now).project == nil)
    }

    @Test func fullFacetPathResolvesAmbiguityAndDuplicateTagsFailAtomically() throws {
        let rows = [PlanItem(title: "工作", project: work, tags: [first]),
                    PlanItem(title: "个人", project: personal, tags: [first, second])]
        var form = PlanForm(PlanItem(title: "归类"), choices: rows)
        #expect(form.labels.count == 2 && form.projects.count == 2)
        #expect(throws: Problem.self) { try PlanWorkflow.facet(work.name, among: form.projects) }
        #expect(throws: Problem.self) { try PlanWorkflow.facet(first.name, among: form.labels) }
        #expect(try PlanWorkflow.facet(work.fullName, among: form.projects) == work)
        form.project = personal.fullName
        form.tags = "\(first.fullName)，\(second.fullName), 新标签"
        let classified = try form.checked(now: now)
        #expect(classified.project == personal && classified.tags.map(\.name) == [first.name, second.name, "新标签"])
        #expect(Array(classified.tags.prefix(2)) == [first, second])
        #expect(form.item.tags.isEmpty)
        form.tags = first.fullName
        try form.addTags()
        #expect(form.tags.isEmpty && form.item.tags == [first])
        let badInputs = ["新标签,\(first.fullName)", "x，x", "x,,y", "x,", "换\n行", "a\u{0}b",
                         String(repeating: "字", count: PlanPolicy.maxFacet + 1),
                         Array(repeating: "标签", count: PlanPolicy.maxTags).joined(separator: ",")]
        for raw in badInputs {
            form.tags = raw
            #expect(throws: Problem.self) { try form.addTags() }
            #expect(form.item.tags == [first] && form.tags == raw)
        }
    }

    @Test("失联副本不提供项目或标签，不覆盖现用路径和同名匹配，原详情仍可查看")
    func retainedCopiesDoNotSupplyEditorChoices() throws {
        let retained = PlanItem(title: Recovery.task, origin: .omniFocus, project: personal, tags: [second],
                                remoteID: Recovery.remote, missing: true)
        let detail = PlanForm(retained, choices: [retained])
        #expect(detail.projects.isEmpty && detail.labels.isEmpty)
        #expect(try detail.checked(now: now) == retained)

        let older = PlanItem(title: Recovery.task, origin: .omniFocus,
                             project: PlanFacet(id: work.id, path: personal.path),
                             tags: [PlanFacet(id: first.id, path: second.path)],
                             remoteID: Recovery.renamed, missing: true)
        let current = PlanItem(title: phrase, project: work, tags: [first])
        var form = PlanForm(PlanItem(title: phrase), choices: [current, retained, older])
        #expect(form.projects == [work] && form.labels == [first])
        form.project = work.name
        form.tags = first.name
        let checked = try form.checked(now: now)
        #expect(checked.project == work && checked.tags == [first])
    }

    @Test("当前目录明确列出的空项目和标签仍可用，恢复同步后自动重新出现")
    func currentCatalogAndRecoveredTasksSupplyChoices() {
        var retained = PlanItem(title: Recovery.task, origin: .omniFocus, project: personal, tags: [second],
                                remoteID: Recovery.remote, missing: true)
        let projects = PlanWorkflow.facets([retained], group: .project, catalogProjects: [personal])
        let tags = PlanTagTree([retained], catalogTags: [second])
        #expect(projects == [personal] && tags.tags == [second])
        #expect(PlanTagTree([retained]).branches.isEmpty)

        retained.missing = false
        let form = PlanForm(PlanItem(title: phrase), choices: [retained])
        #expect(form.projects == [personal] && form.labels == [second])
    }

    @Test func revealingSourceRequiresConfirmationForUnsavedChanges() {
        let seed = PlanItem(title: phrase, planned: now, project: work)
        var form = PlanForm(seed, choices: [])
        #expect(form.hasChanges(since: nil))
        #expect(!form.hasChanges(since: seed))
        form.tags = first.name
        #expect(form.hasChanges(since: seed))
        form.tags = ""
        form.project = personal.fullName
        #expect(form.hasChanges(since: seed))
        form.project = work.fullName
        form.reason = phrase
        #expect(form.hasChanges(since: seed))
        form.reason = ""
        form.item.note = phrase
        #expect(form.hasChanges(since: seed))
    }

    @Test func remoteFormPreservesSourceFieldsAndRefusesLocalStatusChanges() throws {
        let external = PlanItem(title: "外部任务", origin: .omniFocus, status: .done,
                                completed: now, due: now, project: work, tags: [first], remoteID: "remote1")
        for status in PlanStatus.allCases {
            #expect(throws: Problem.self) { try PlanWorkflow.updating(external, status: status, now: now) }
        }
        var form = PlanForm(external, choices: [external])
        form.tags = second.fullName
        form.project = personal.fullName
        form.item.note = "本机备注"
        form.item.extra = true
        form.item.planned = now
        let checked = try form.checked(now: now)
        #expect(checked.status == external.status && checked.completed == external.completed)
        #expect(checked.due == external.due && checked.title == external.title && checked.remoteID == external.remoteID)
        #expect(checked.tags == external.tags && checked.project == external.project)
        #expect(checked.extra && checked.note == "本机备注" && checked.planned == now)
    }

    @Test func selectionTitleRespectsWholeCharactersFirstLineAndByteBudget() {
        #expect(PlanWorkflow.title("  第一\t行\n下一行") == "第一 行")
        let title = String(repeating: "𠮷", count: PlanPolicy.maxTitle + 1)
        #expect(PlanWorkflow.title(title).count == PlanPolicy.maxTitle)
        let combining = "e" + String(repeating: "\u{301}", count: PlanPolicy.maxTitle * MemoryLayout<Unicode.Scalar>.size)
        #expect(PlanWorkflow.title("开头" + combining) == "开头")
    }
}
