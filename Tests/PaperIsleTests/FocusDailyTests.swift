import AppKit
import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("专注文字追加到本机工作日报", .serialized)
struct FocusDailyTests {
    private enum Sample {
        static let folder = OmniCatalog.Folder(id: "branchA", name: "样本目录", parentID: nil)
        static let other = OmniCatalog.Folder(id: "branchB", name: folder.name, parentID: nil)
        static let project = PlanFacet(id: ActionFixture.facet.id, path: [folder.name, ActionFixture.facet.name])
        static let twin = PlanFacet(id: "twin", path: project.path)
        static let tag = ActionFixture.wait
        static let customer = OmniCustomerScope(folderID: folder.id, projectID: project.id, tagID: tag.id)
        static let filter = OmniTodayIndex.Filter(customer: customer)
        static let task = "focusTask", done = "已核对样稿", unrelated = "另一个目录的成果"
        static let selected = "校对附录", excluded = "不发送的专注文字"
        static let original = "  保留旧版尾部空格  ", earlier = "先前版本", upcoming = "下一次复核"
        static let external = "保留原对外稿", changed = "另一窗口的编辑"
        static let invalid = [" \n", "无效\0", String(repeating: "字", count: WorkDayReport.summaryLimit + 1)]

        static func snapshot(day: Date) -> OmniSnapshot {
            let records = [
                OmniPlanRecord(id: task, title: excluded, project: project, tags: [tag],
                               planned: nil, due: nil, completed: nil, status: .open),
                OmniPlanRecord(id: project.id, title: done, project: project, tags: [tag],
                               planned: nil, due: nil, completed: day, status: .completed),
                OmniPlanRecord(id: twin.id, title: unrelated, project: twin, tags: [tag],
                               planned: nil, due: nil, completed: day, status: .completed)
            ]
            let projects = [
                OmniCatalog.Project(id: project.id, name: project.name, folderID: folder.id, status: .active),
                OmniCatalog.Project(id: twin.id, name: twin.name, folderID: other.id, status: .active)
            ]
            let metadata = ActionFixture.catalog(records.map { ActionFixture.item($0.id) })
            let catalog = OmniCatalog(folders: [folder, other], projects: projects, taskIDs: metadata.taskIDs,
                parents: [:], tags: [tag], plannedDates: [:], displayOnly: [],
                completionStates: metadata.completionStates, taskMeta: metadata.taskMeta)
            return .init(items: records, catalog: catalog)
        }
    }

    private typealias S = Sample

    @MainActor private struct Fixture {
        let model: Workspace
        let session: FocusSessionState
        let target: FocusMaterialTarget
        let day: Date
        var archive: ReportArchive { ReportArchive(home: model.plans.reportHome) }
        var source: ReportSourceStamp { .capture(store: model.plans, shelves: model.shelves) }

        func action() throws -> FocusDailyAppend { try FocusDailyAppend(model: model, target: target) }

        func entry(_ summary: String = S.original, on date: Date? = nil, filter: OmniTodayIndex.Filter = S.filter,
                   options: WorkDayOptions = .init(), layout: ReportLayout? = nil) -> ReportEntry {
            let context = ReportContext(kind: .day, date: date ?? day, filter: filter)
            return ReportEntry(context: context, source: source.usingLinks(options.includeLinks),
                content: .daily(.init(date: context.date, options: options, summary: summary)), layout: layout)
        }

        func seed(_ entry: ReportEntry, replacing prior: ReportJournal? = nil) throws -> ReportJournal {
            try archive.save(entry, id: prior?.id ?? UUID(), expected: prior?.revision, checkpoint: prior != nil)
        }

        func listing(_ book: ReportJournal) throws -> ReportArchive.Listing {
            let rows = try archive.list().entries
            return try #require(rows.first { $0.id == book.id })
        }
    }

    private func isolated(linkCompleted: Bool = false, _ run: (Fixture) async throws -> Void) async throws {
        try await SOPFixture.run { model, note in
            let day = try #require(WorkDay.previousOrNext(.now, by: WeekPolicy.prior))
            try model.plans.mergeSnapshot(S.snapshot(day: day), links: [])
            if linkCompleted {
                let done = try #require(model.plans.items.first { $0.remoteID == S.project.id })
                _ = try model.plans.attachDocument(done, to: note, version: model.plans.generation)
            }
            let item = try #require(model.plans.items.first { $0.remoteID == S.task })
            var filter = PlanFilter(scope: .day)
            filter.setCustomer(S.customer)
            let session = FocusSessionState(item: item, returnFilter: filter)
            session.noteDraft = S.excluded
            session.elapsedSeconds = FocusTimerMath.secondsPerMinute
            model.installFocus(session)
            defer { model.endFocusSession(reopenPlanner: false) }
            let target = FocusMaterialTarget(model: model, session: session, item: item)
            try await run(.init(model: model, session: session, target: target, day: day))
        }
    }

    @Test("旧版恢复没有客户范围，保留专注备注和计时，禁止回退到全部任务的日报")
    func legacyScopeIsUnknown() async throws {
        try await isolated { f in
            let before = f.session.checkpoint()
            let legacy = FocusResume(schema: before.schema, taskID: before.taskID, identity: before.identity,
                                     original: before.original, draft: before.draft, elapsed: before.elapsed,
                                     banked: before.banked, countdown: before.countdown, sleep: before.sleep)
            try legacy.persist(home: f.model.files.home)
            let recovered = try FocusResume.take(home: f.model.files.home)
            let session = FocusSessionState(resuming: try #require(recovered))
            f.model.installFocus(session)
            let target = FocusMaterialTarget(model: f.model, session: session, item: f.target.item)
            #expect(!session.hasFocusScope)
            #expect(session.noteDraft == before.draft && session.elapsedSeconds == before.elapsed)
            #expect(throws: Problem.self) { try FocusDailyAppend(model: f.model, target: target) }
            var grouped = f.session.returnFilter
            grouped.selected = [S.tag.id]
            let checkpoint = FocusSessionState(item: f.target.item, returnFilter: grouped).checkpoint()
            let restored = FocusSessionState(resuming: checkpoint)
            f.model.installFocus(restored)
            let restoredTarget = FocusMaterialTarget(model: f.model, session: restored, item: f.target.item)
            #expect(!restored.hasFocusScope)
            #expect(throws: Problem.self) { try FocusDailyAppend(model: f.model, target: restoredTarget) }
            #expect(try f.archive.list().entries.isEmpty)
        }
    }

    @Test("恢复后只读写原客户、来源、项目和标签完全匹配的日报", arguments: CustomerSources.allCases)
    func recoveredCustomerScope(_ sources: CustomerSources) async throws {
        try await isolated { f in
            var customer = S.customer
            customer.sources = sources
            var filter = PlanFilter(scope: .day)
            filter.setCustomer(customer)
            let original = FocusSessionState(item: f.target.item, returnFilter: filter)
            try original.checkpoint().persist(home: f.model.files.home)
            let recovered = try FocusResume.take(home: f.model.files.home)
            let session = FocusSessionState(resuming: try #require(recovered))
            f.model.installFocus(session)
            #expect(session.hasFocusScope && session.returnFilter.customer == customer)
            #expect(session.returnFilter.source == filter.source)
            let target = FocusMaterialTarget(model: f.model, session: session, item: f.target.item)
            let action = try FocusDailyAppend(model: f.model, target: target)
            let expected = OmniTodayIndex.Filter(customer: customer)
            let matching = try f.seed(f.entry(filter: expected))
            let unrestricted = try f.seed(f.entry(filter: .init()))
            let rows = try await action.drafts(on: f.day, in: f.model)
            #expect(rows.map(\.id) == [matching.id])
            let draft = try #require(rows.first)
            let preview = try await action.preview(on: f.day, draft: draft, text: S.selected, in: f.model)
            #expect(preview.markdown.contains(S.done) && !preview.markdown.contains(S.unrelated))
            let saved = try await action.confirm(preview, in: f.model)
            let reopened = try f.archive.read(matching.id)
            #expect(reopened.revision == saved.revision && reopened.current.context.filter == expected)
            #expect(try f.archive.read(unrestricted.id).revision == unrestricted.revision)
        }
    }

    @Test("保留计划单项分组，拒绝多选、隐藏标签、不同来源和无法表达的知识库筛选")
    func plannerRestrictions() throws {
        let item = PlanItem(title: S.excluded, origin: .omniFocus, project: S.project, tags: [S.tag], remoteID: S.task)
        var filter = PlanFilter(scope: .day, source: .omniFocus, selected: [S.project.id])
        var preferences = PlanPreferences(group: .project)
        func result() throws -> OmniTodayIndex.Filter {
            try FocusDailyRule.filter(for: filter, item: item, preferences: preferences)
        }
        #expect(try result().project == .project(S.project.id))
        filter.selected.insert(S.twin.id)
        #expect(throws: Problem.self) { try result() }
        filter.selected = [S.tag.id]
        preferences.group = .tag
        #expect(try result().tag == .tag(S.tag.id))
        filter.source = .local
        #expect(throws: Problem.self) { try result() }
        filter.source = .omniFocus
        preferences.hidden = filter.selected
        #expect(throws: Problem.self) { try result() }
        preferences.group = .library
        filter.selected = [PlanProjection.unassigned]
        #expect(throws: Problem.self) { try result() }
    }

    @Test("原分组未知或改变时，未分配项目和知识库不能改作无标签日报")
    func unassignedGroupCannotChangeMeaning() async throws {
        try await SOPFixture.run { model, _ in
            let row = OmniPlanRecord(id: S.task, title: S.excluded, project: nil, tags: [],
                                     planned: nil, due: nil, completed: nil, status: .open)
            let catalog = ActionFixture.catalog([ActionFixture.item(S.task)])
            try model.plans.mergeSnapshot(.init(items: [row], catalog: catalog), links: [])
            let item = try #require(model.plans.items.first { $0.remoteID == S.task })
            let filter = PlanFilter(scope: .day, source: .omniFocus, selected: [PlanProjection.unassigned])
            let day = PlanPolicy.calendar.startOfDay(for: .now)
            defer { model.endFocusSession(reopenPlanner: false) }
            let groups: [PlanGroup?] = [.project, .library, nil]
            for group in groups {
                var preferences = model.plans.preferences
                preferences.group = group ?? .tag
                try model.plans.configure(preferences)
                let session = FocusSessionState(item: item, returnFilter: filter, focusGroup: group)
                model.installFocus(session)
                preferences.group = .tag
                try model.plans.configure(preferences)
                let target = FocusMaterialTarget(model: model, session: session, item: item)
                #expect(throws: Problem.self) { try target.validate(model) }
                #expect(throws: Problem.self) { try FocusDailyAppend(model: model, target: target) }
            }
            let valid = FocusSessionState(item: item, returnFilter: filter, focusGroup: .tag)
            model.installFocus(valid)
            let target = FocusMaterialTarget(model: model, session: valid, item: item)
            let action = try FocusDailyAppend(model: model, target: target)
            _ = try await action.preview(on: day, draft: nil, text: S.selected, in: model)
            #expect(try ReportArchive(home: model.plans.reportHome).list().entries.isEmpty)
        }
    }

    @Test("新建前只预览，确认只写选中文字，不保存计时、不发布，重复点击仅写一次")
    func newReport() async throws {
        try await isolated { f in
            let before = f.session.checkpoint()
            let library = try #require(f.model.shelves.first?.library)
            let jot = try FocusJotDraft(home: f.model.files.home, session: f.session)
            f.session.jot = jot
            let text = [S.excluded, S.selected].joined(separator: PlanReport.Format.newline)
            try jot.edit(text)
            let editor = FocusJotTextView(frame: .zero)
            jot.attach(editor)
            editor.setSelectedRange((text as NSString).range(of: S.selected))
            jot.textViewDidChangeSelection(.init(name: NSTextView.didChangeSelectionNotification, object: editor))
            let selection = try jot.beginPreview(selectedOnly: true)
            defer { withExtendedLifetime(editor) { jot.endPreview() } }
            let action = try f.action()
            let oldDay = try #require(WorkDay.previousOrNext(f.day, by: WeekPolicy.prior))
            let abandoned = try await action.preview(on: oldDay, draft: nil, text: selection.text, in: f.model)
            let preview = try await action.preview(on: f.day, draft: nil, text: selection.text, in: f.model)
            #expect(preview.date == f.day && preview.original.isEmpty && preview.addition == S.selected)
            #expect(preview.summary == S.selected && !preview.scope.isEmpty)
            #expect(preview.markdown.contains(S.done) && preview.markdown.contains(S.selected))
            #expect(!preview.markdown.contains(S.unrelated) && !preview.markdown.contains(S.excluded))
            await #expect(throws: (any Error).self) { try await action.confirm(abandoned, in: f.model) }
            #expect(try f.archive.list().entries.isEmpty)
            let saved = try await action.confirm(preview, in: f.model)
            #expect(!f.session.savingDaily)
            await #expect(throws: (any Error).self) { try await action.confirm(preview, in: f.model) }
            await #expect(throws: (any Error).self) {
                try await action.preview(on: f.day, draft: nil, text: selection.text, in: f.model)
            }
            #expect(try f.archive.list().entries.map(\.id) == [saved.id])
            let reopened = try f.archive.read(saved.id)
            #expect(reopened.history.isEmpty && reopened.revision == saved.revision)
            #expect(reopened.current.context == f.entry().context)
            #expect(reopened.current.content == .daily(.init(date: f.day, summary: S.selected)))
            #expect(reopened.current.source == f.source.usingLinks(false))
            #expect(reopened.current.snapshot == preview.markdown)
            #expect(try FocusJotDraft(home: f.model.files.home, session: f.session).text == text)
            #expect(f.session.checkpoint() == before && f.model.plans.generation == f.target.version)
            #expect(PlanStore(home: f.archive.home).items == f.model.plans.items)
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
            #expect(try PublicationStore.load(home: f.archive.home).items.isEmpty)
            #expect(!f.model.omniWrites.busy && f.model.omniRefresh.reading == nil)
        }
    }

    @Test("保留草稿格式、旧总结和全部检查点，重新打开时阻止重复后缀")
    func appendToSelectedDraft() async throws {
        try await isolated { f in
            let options = WorkDayOptions(groupByProject: false, showTime: false,
                                        includeUpcoming: true, upcomingNote: S.upcoming)
            let layout = ReportLayout(name: S.earlier, title: S.done, audience: .team,
                                      blocks: [.init(field: .summary, heading: WorkDayUI.summary)])
            let earlier = try f.seed(f.entry(S.earlier, options: options, layout: layout))
            let current = try f.seed(f.entry(options: options, layout: layout), replacing: earlier)
            let untouched = try f.seed(f.entry(S.changed))
            let action = try f.action()
            let rows = try await action.drafts(on: f.day, in: f.model)
            let choice = try #require(rows.first { $0.id == current.id })
            let text = PlanReport.Format.space + S.selected + PlanReport.Format.newline
            let preview = try await action.preview(on: f.day, draft: choice, text: text, in: f.model)
            let summary = S.original + PlanReport.Format.paragraph + text
            #expect(preview.original == S.original && preview.addition == text)
            #expect(preview.summary.utf8.elementsEqual(summary.utf8))
            #expect(try f.archive.read(current.id).revision == current.revision)
            let saved = try await action.confirm(preview, in: f.model)
            await #expect(throws: (any Error).self) { try await action.confirm(preview, in: f.model) }
            await #expect(throws: (any Error).self) {
                try await action.preview(on: f.day, draft: nil, text: text, in: f.model)
            }
            let reopened = try f.archive.read(current.id)
            #expect(saved.id == current.id && saved.revision == reopened.revision)
            #expect(reopened.current.content == .daily(.init(date: f.day, options: options, summary: summary)))
            #expect(reopened.current.layout == layout && reopened.current.snapshot == preview.markdown)
            #expect(reopened.history.map(\.id) == [earlier.current.id, current.current.id])
            #expect(reopened.history.last?.content == current.current.content)
            #expect(try f.archive.read(untouched.id).revision == untouched.revision)
            let next = try f.action()
            let row = try f.listing(reopened)
            await #expect(throws: (any Error).self) {
                try await next.preview(on: f.day, draft: row, text: text, in: f.model)
            }
            #expect(try f.archive.read(saved.id).revision == saved.revision)
        }
    }

    @Test("只列所选日期和当前范围的日报，直接传入同名客户或对外稿仍会拒绝")
    func exactScope() async throws {
        try await isolated { f in
            let same = try f.seed(f.entry())
            let prior = try #require(WorkDay.previousOrNext(f.day, by: WeekPolicy.prior))
            let delivery = ReportContext(kind: .project, date: f.day, filter: .init(project: .project(S.project.id)))
            var external = DeliveryDraft()
            external.external.summary = S.external
            var rejected = try [
                f.seed(f.entry(on: prior)),
                f.seed(ReportEntry(context: delivery, source: f.source, content: .delivery(external)))
            ]
            var other = S.customer
            other.folderID = S.other.id
            other.projectID = S.twin.id
            var mixed = S.customer
            mixed.sources = .all
            var wider = S.customer
            wider.tagID = nil
            var project = S.customer
            project.projectID = nil
            for scope in [other, mixed, wider, project] {
                rejected.append(try f.seed(f.entry(filter: .init(customer: scope))))
            }
            let action = try f.action()
            let choices = try await action.drafts(on: f.day, in: f.model)
            #expect(choices.map(\.id) == [same.id])
            for book in rejected {
                let choice = try f.listing(book)
                await #expect(throws: (any Error).self) {
                    try await action.preview(on: f.day, draft: choice, text: S.selected, in: f.model)
                }
                #expect(try f.archive.read(book.id).revision == book.revision)
            }
            #expect(try f.archive.read(same.id).revision == same.revision)
        }
    }

    @Test("本机任务要求显式选中全部来源，且当前任务仍属于所选客户")
    func localRequiresMatchingCustomer() async throws {
        try await isolated { f in
            let local = PlanItem(title: S.excluded, project: S.project, tags: [S.tag])
            try f.model.plans.save(local, replacing: nil)
            @MainActor func action(_ customer: OmniCustomerScope) throws -> FocusDailyAppend {
                var filter = PlanFilter(scope: .day)
                filter.setCustomer(customer)
                let session = FocusSessionState(item: local, returnFilter: filter)
                f.model.installFocus(session)
                let target = FocusMaterialTarget(model: f.model, session: session, item: local)
                return try FocusDailyAppend(model: f.model, target: target)
            }
            #expect(throws: Problem.self) { try action(S.customer) }
            let other = OmniCustomerScope(folderID: S.other.id, projectID: S.twin.id, tagID: S.tag.id, sources: .all)
            await #expect(throws: (any Error).self) {
                try await action(other).preview(on: f.day, draft: nil, text: S.selected, in: f.model)
            }
            var mixed = S.customer
            mixed.sources = .all
            let valid = try action(mixed)
            let preview = try await valid.preview(on: f.day, draft: nil, text: S.selected, in: f.model)
            #expect(preview.scope.contains(CustomerSources.all.label) && !preview.markdown.contains(S.unrelated))
            #expect(try f.archive.list().entries.isEmpty)
        }
    }

    @Test("非法日期和文字、合并后超限、改写、隐藏、过期和满历史稿均不落盘")
    func invalidInputs() async throws {
        try await isolated { f in
            let action = try f.action()
            let future = try #require(PlanPolicy.calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: f.day))
            for date in [future, .distantPast, Date(timeIntervalSinceReferenceDate: .nan)] {
                await #expect(throws: (any Error).self) {
                    try await action.preview(on: date, draft: nil, text: S.selected, in: f.model)
                }
            }
            for text in S.invalid {
                await #expect(throws: (any Error).self) {
                    try await action.preview(on: f.day, draft: nil, text: text, in: f.model)
                }
            }
            #expect(try f.archive.list().entries.isEmpty)
            let hidden = ReportLayout(name: S.earlier, title: S.done, audience: .team,
                                      blocks: [.init(field: .results, heading: S.done)])
            var edited = f.entry()
            edited.composition = S.changed
            var derived = f.entry()
            derived.content = .daily(.init(date: f.day, summary: S.changed, derivedSummary: true))
            let stale = ReportEntry(context: edited.context, source: .init(plan: ReportSourceStamp.digest(nil)),
                                    content: edited.content)
            var full = try f.seed(f.entry())
            for _ in .zero..<ReportPolicy.maxHistory {
                full = try f.seed(f.entry(), replacing: full)
            }
            let limit = String(repeating: "字", count: WorkDayReport.summaryLimit)
            let books = try [full, f.seed(f.entry(limit)), f.seed(edited), f.seed(derived),
                             f.seed(stale), f.seed(f.entry(layout: hidden))]
            for book in books {
                let choice = try f.listing(book)
                await #expect(throws: (any Error).self) {
                    try await action.preview(on: f.day, draft: choice, text: S.selected, in: f.model)
                }
                #expect(try f.archive.read(book.id).revision == book.revision)
            }
            #expect(try f.archive.read(full.id).history.map(\.id) == full.history.map(\.id))
        }
    }

    @Test("预览后原稿被删除或内容变更，即使版本标识不变也不覆盖")
    func staleBytesAndRemoval() async throws {
        try await isolated { f in
            let initial = try f.seed(f.entry())
            let action = try f.action()
            let preview = try await action.preview(on: f.day, draft: f.listing(initial), text: S.selected, in: f.model)
            let url = f.archive.home.appending(path: initial.id.uuidString + ReportPolicy.file)
            var changed = initial
            changed.current.content = f.entry(S.changed).content
            let bytes = try JSONEncoder().encode(changed)
            try bytes.write(to: url)
            let updated = try f.archive.read(initial.id)
            #expect(updated.revision.id == initial.revision.id && updated.revision.digest != initial.revision.digest)
            await #expect(throws: (any Error).self) { try await action.confirm(preview, in: f.model) }
            #expect(!f.session.savingDaily)
            #expect(try Data(contentsOf: url) == bytes)
            let fresh = try f.action()
            let next = try await fresh.preview(on: f.day, draft: f.listing(updated), text: S.selected, in: f.model)
            try f.archive.remove(id: updated.id, expected: updated.revision)
            await #expect(throws: (any Error).self) { try await fresh.confirm(next, in: f.model) }
            #expect(try f.archive.list().entries.isEmpty)
        }
    }

    @Test("外部改名后阻止写入旧链接，未引用资料的日报仍可保存")
    func linkedDocumentChangedOnDisk() async throws {
        try await isolated(linkCompleted: true) { f in
            let task = try #require(f.model.plans.items.first { $0.remoteID == S.project.id })
            let key = try #require(task.key)
            let note = try #require(f.model.materialEntry(key))
            let linked = try f.seed(f.entry(options: .init(includeLinks: true)))
            let choice = try f.listing(linked)
            let action = try f.action()
            let preview = try await action.preview(on: f.day, draft: choice, text: S.selected, in: f.model)
            try #require(preview.markdown.contains(key.link))
            var renamed = note.doc
            renamed.title = S.changed
            _ = try LibraryStore.save(renamed, in: note.library)
            try #require(f.model.materialEntry(key)?.doc.title == note.doc.title)
            await #expect(throws: (any Error).self) { try await action.confirm(preview, in: f.model) }
            #expect(!f.session.savingDaily)
            let original = try f.archive.read(linked.id)
            #expect(original.revision == linked.revision && original.history.isEmpty)
            let next = try f.action()
            await #expect(throws: (any Error).self) {
                try await next.preview(on: f.day, draft: choice, text: S.selected, in: f.model)
            }
            let plain = try await next.preview(on: f.day, draft: nil, text: S.selected, in: f.model)
            #expect(!plain.markdown.contains(key.link))
            let saved = try await next.confirm(plain, in: f.model)
            #expect(saved.id != linked.id)
            #expect(try f.archive.read(linked.id).revision == linked.revision)
        }
    }

    @Test("已标记异常的库不得向日报提供资料标题")
    func blockedLibraryDoesNotEnterReport() async throws {
        try await isolated(linkCompleted: true) { f in
            let task = try #require(f.model.plans.items.first { $0.remoteID == S.project.id })
            let key = try #require(task.key)
            let linked = try f.seed(f.entry(options: .init(includeLinks: true)))
            f.model.markdownNotice(S.changed, id: key.library)
            let action = try f.action()
            let choice = try f.listing(linked)
            await #expect(throws: Problem.self) {
                try await action.preview(on: f.day, draft: choice, text: S.selected, in: f.model)
            }
            #expect(try f.archive.read(linked.id).revision == linked.revision)
        }
    }

    @Test("第二次提交不得清除正在写入的日报状态")
    func concurrentConfirmationPreservesBusyState() async throws {
        try await isolated { f in
            let action = try f.action()
            let preview = try await action.preview(on: f.day, draft: nil, text: S.selected, in: f.model)
            f.session.savingDaily = true
            defer { f.session.savingDaily = false }
            #expect(!f.model.stageFocusExit())
            f.model.endFocusSession(reopenPlanner: false)
            #expect(f.model.focusSession?.id == f.session.id)
            await #expect(throws: Problem.self) { try await action.confirm(preview, in: f.model) }
            #expect(f.session.savingDaily)
            #expect(try f.archive.list().entries.isEmpty)
        }
    }

    enum Change: CaseIterable, Sendable {
        case session, workScope, permission, diskPermission, diskPlan, jot, replacedSelection, cancelled
    }

    @Test("预览后切换任务、修改来源、撤权或取消，确认时不写入", arguments: Change.allCases)
    func invalidatedBeforeConfirmation(_ change: Change) async throws {
        try await isolated { f in
            let model = f.model
            let initial = try f.seed(f.entry())
            let jot = try FocusJotDraft(home: f.archive.home, session: f.session)
            try jot.edit(S.selected)
            f.session.jot = jot
            let source = try jot.beginPreview(selectedOnly: false)
            defer { jot.endPreview() }
            let action = try f.action()
            let choice = try f.listing(initial)
            let preview = try await action.preview(on: f.day, draft: choice, text: source.text, in: model)
            switch change {
            case .session:
                model.installFocus(.init(item: f.target.item, returnFilter: f.session.returnFilter))
            case .workScope:
                var preferences = model.plans.preferences
                preferences.workScope = .init(excludedProjects: [S.project.id])
                try model.plans.configure(preferences)
            case .permission:
                try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
                try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            case .diskPermission:
                var settings = try LocalState.read(from: model.files.settings)
                settings.extensions?.set(.omniFocus, enabled: false)
                try settings.save(to: model.files.settings)
                #expect(model.omniEnabled)
            case .diskPlan:
                try PlanStore(home: f.archive.home).save(PlanItem(title: S.changed), replacing: nil)
            case .jot:
                let other = try FocusJotDraft(home: f.archive.home, session: f.session)
                try other.edit(S.changed)
                try other.edit(source.text)
            case .replacedSelection:
                jot.endPreview()
                _ = try jot.beginPreview(selectedOnly: false)
            case .cancelled:
                break
            }
            let confirm = Task { @MainActor in try await action.confirm(preview, in: model) }
            if change == .cancelled { confirm.cancel() }
            await #expect(throws: (any Error).self) { try await confirm.value }
            #expect(try f.archive.read(initial.id).revision == initial.revision)
            #expect(try f.archive.list().entries.map(\.id) == [initial.id])
        }
    }

    @Test("拿到归档锁后授权校验失败，保留原文件及所有历史")
    func finalValidationRejectsWrite() throws {
        enum Revocation: Error { case denied }
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = ReportArchive(home: home)
        let date = PlanPolicy.calendar.startOfDay(for: .now)
        let context = ReportContext(kind: .day, date: date, filter: .init())
        let source = ReportSourceStamp(plan: ReportSourceStamp.digest(nil))
        let original = ReportEntry(context: context, source: source, content: .daily(.init(date: date, summary: S.original)))
        let initial = try archive.save(original, id: UUID(), expected: nil, checkpoint: false)
        let file = home.appending(path: initial.id.uuidString + ReportPolicy.file)
        let baseline = try Data(contentsOf: file)
        let updated = ReportEntry(context: context, source: source, content: .daily(.init(date: date, summary: S.changed)))
        #expect(throws: Revocation.self) {
            try archive.save(updated, id: initial.id, expected: initial.revision, checkpoint: true,
                             validateBeforeWrite: { throw Revocation.denied })
        }
        #expect(try Data(contentsOf: file) == baseline)
        #expect(try archive.list().entries.map(\.id) == [initial.id])
    }
}
