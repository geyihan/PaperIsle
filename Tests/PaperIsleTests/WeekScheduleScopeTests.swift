import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("跨周工作范围和批量改期核对")
@MainActor
struct WeekScheduleScopeTests {
    private enum S {
        static let monday = "2026-12-14", yearEnd = "2026-12-28"
        static let title = "更新书目", reason = "调整展期", published = "正式书单", rehearsal = "内部演练"
        static let first = "north", other = "south", group = "stage", current = "阅读季"
        static let project = PlanFacet(id: "edition", path: [published, current])
        static let excluded = PlanFacet(id: "sandbox", path: [rehearsal, current])
        static let allowed = 5, omitted = 2, nextDay = 1
        static let second: TimeInterval = 1
        static let rule = PlanWorkScope(excludedProjects: [excluded.id])
        static let folders = [
            OmniCatalog.Folder(id: first, name: published, parentID: nil),
            OmniCatalog.Folder(id: group, name: rehearsal, parentID: first),
            OmniCatalog.Folder(id: other, name: title, parentID: group)
        ]
        static let scoped = PlanWorkScope(includedFolders: [first], excludedFolders: [group])
        static let peer = OmniCatalog.Project(id: excluded.id, name: current, folderID: other)
        static func catalog(folder: String = first) -> OmniCatalog {
            OmniCatalog(folders: folders, projects: [.init(id: project.id, name: current, folderID: folder), peer],
                        taskIDs: [], parents: [:], tags: [], plannedDates: [:], displayOnly: [])
        }
    }

    private func isolated(_ run: (PlanStore, URL, Date, Date) throws -> Void) throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        let start = try WeekPolicy.decode(S.monday)
        try run(PlanStore(home: home), home, start, #require(WeekPolicy.shift(start, by: WeekPolicy.next)))
    }

    @Test("两周的列表和全选使用同一范围，伪造拖入和混入已排除 ID 均被拒绝")
    func filteredBatch() throws {
        try isolated { store, home, start, next in
            let allowed = (0..<S.allowed).map { _ in PlanItem(title: S.title, planned: start, project: S.project) }
            let excluded = (0..<S.omitted).map { _ in PlanItem(title: S.title, planned: start, project: S.excluded) }
            let later = PlanItem(title: S.title, planned: next, project: S.excluded)
            for row in allowed + excluded + [later] { try store.save(row, replacing: nil) }
            try store.configure(.init(workRules: S.rule))
            let board = try WeekSchedule(items: store.items, start: start, workScope: store.preferences.workScope)
            let first = try board.preview(.init())
            #expect(first.waiting.count == S.allowed && first.selectable == Set(allowed.map(\.id)))
            #expect(first.byDay.isEmpty)
            let draft = WeekScheduleDraft(selected: first.selectable)
            let staged = try board.assigning(first.selectable, to: next, draft: draft)
            let version = store.generation
            for row in excluded + [later] {
                let session = UUID()
                let payload = WeekScheduleTransfer(session: session, task: row.id, from: try #require(row.planned))
                let day = try #require(PlanPolicy.calendar.date(byAdding: .day, value: S.nextDay, to: next))
                #expect(throws: Problem.self) { try board.drop([payload], session: session, on: day, draft: draft) }
                var forged = staged
                forged.changes[row.id] = day
                #expect(throws: Problem.self) { try board.preview(forged) }
                #expect(throws: Problem.self) {
                    try store.reschedule(start: start, changes: forged.changes, reason: S.reason, version: version)
                }
            }
            #expect(store.generation == version && store.weeks.isEmpty)
            try store.reschedule(start: start, changes: staged.changes, reason: S.reason, version: version)
            let disk = PlanStore(home: home)
            #expect(disk.items.filter { !$0.moves.isEmpty }.count == S.allowed)
            #expect(disk.items.filter { $0.project == S.excluded }.allSatisfy { $0.moves.isEmpty && $0.original == $0.planned })
            let frozen = try #require(disk.weeks.first)
            #expect(Set(frozen.entries.map(\.id)) == Set((allowed + excluded).map(\.id)))
        }
    }

    @Test("超过截止日的冲突可以预览和改选，跨年当日及未设置截止日期的任务可应用")
    func repairDeadline() throws {
        let start = try WeekPolicy.decode(S.yearEnd)
        let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: S.nextDay, to: next))
        let a = PlanItem(title: S.title, planned: start, due: next)
        let b = PlanItem(title: S.title, planned: start, due: later.addingTimeInterval(S.second))
        let c = PlanItem(title: S.title, planned: start)
        let board = try WeekSchedule(items: [a, b, c], start: start)
        var draft = try board.assigning([a.id, b.id, c.id], to: later, draft: .init(reason: S.reason))
        let page = try board.preview(draft)
        #expect(page.conflicts == [a.id] && page.changed.count == draft.changes.count)
        #expect(page.changed.first { $0.id == a.id }?.due == next)
        let original = draft
        var called = false
        #expect(throws: Problem.self) { try board.apply(&draft) { _, _ in called = true } }
        #expect(!called && draft == original)
        draft = try board.assigning([a.id], to: next, draft: draft)
        #expect(try board.preview(draft).conflicts.isEmpty)
        try board.apply(&draft) { changes, _ in
            #expect(changes == [a.id: next, b.id: later, c.id: later])
            called = true
        }
        #expect(called && !draft.dirty)
    }

    @Test("一项已到期时整批不落盘，不产生快照或改期历史，移出后只保存其余任务")
    func atomicFailure() throws {
        try isolated { store, home, start, next in
            let invalid = PlanItem(title: S.title, planned: start, due: next.addingTimeInterval(-S.second))
            let valid = PlanItem(title: S.title, planned: start, due: next)
            for row in [valid, invalid] { try store.save(row, replacing: nil) }
            let file = home.appending(path: PlanArchivePolicy.file)
            let bytes = try Data(contentsOf: file), version = store.generation
            var changes = [invalid.id: next, valid.id: next]
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: changes, reason: S.reason, version: version)
            }
            #expect(try Data(contentsOf: file) == bytes)
            #expect(store.generation == version && store.weeks.isEmpty)
            changes.removeValue(forKey: invalid.id)
            try store.reschedule(start: start, changes: changes, reason: S.reason, version: version)
            let disk = PlanStore(home: home)
            #expect(disk.items.first { $0.id == valid.id }?.planned == next)
            #expect(disk.items.first { $0.id == invalid.id }?.planned == start)
            #expect(Set(disk.weeks.first?.entries.map(\.id) ?? []) == [invalid.id, valid.id])
        }
    }

    @Test("只调整下周原有任务时同样拒绝越过截止，拖回原日自动撤回")
    func existingDay() throws {
        try isolated { store, _, start, next in
            let item = PlanItem(title: S.title, planned: next, due: next)
            try store.save(item, replacing: nil)
            let board = try WeekSchedule(items: store.items, start: start)
            let session = UUID(), later = board.days[S.nextDay]
            let payload = WeekScheduleTransfer(session: session, task: item.id, from: next)
            let draft = try board.drop([payload], session: session, on: later, draft: .init())
            #expect(try board.preview(draft).conflicts == [item.id])
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: draft.changes, reason: S.reason, version: store.generation)
            }
            let reset = try board.assigning([item.id], to: next, draft: draft)
            #expect(!reset.dirty && store.weeks.isEmpty)
        }
    }

    @Test("纳入和排除文件夹按最新目录解析，目录失效或关闭扩展时不放宽范围")
    func directoryAndOwnership() throws {
        try isolated { store, _, start, next in
            try store.mergeSnapshot(.init(items: [], catalog: S.catalog()), links: [], at: start)
            let old = PlanFacet(id: S.project.id, path: [S.rehearsal, S.title])
            let task = PlanItem(title: S.title, planned: start, project: old)
            let peer = PlanItem(title: S.title, planned: next, project: S.excluded)
            for item in [task, peer, PlanItem(title: S.title, planned: start)] { try store.save(item, replacing: nil) }
            try store.configure(.init(workRules: S.scoped))
            let board = try WeekSchedule(items: store.items, start: start, workScope: S.scoped, catalog: store.catalog)
            let page = try board.preview(.init())
            #expect(page.selectable == [task.id] && page.byDay.isEmpty && page.waiting.first?.project == S.project)
            #expect(throws: Problem.self) { try WeekSchedule(items: store.items, start: start, workScope: S.scoped) }
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: [task.id: next], reason: S.reason,
                                     version: store.generation, omniEnabled: false)
            }
            try store.reschedule(start: start, changes: [task.id: next], reason: S.reason,
                                 version: store.generation, omniEnabled: true)
            #expect(store.items.first { $0.id == task.id }?.project == old)
        }
    }

    @Test("目录移动或工作范围变更后，旧预览不能提交或通过刷新恢复被排除的选择", arguments: [true, false])
    func staleSchedule(directoryChanged: Bool) throws {
        try isolated { store, home, start, next in
            try store.mergeSnapshot(.init(items: [], catalog: S.catalog()), links: [], at: start)
            let item = PlanItem(title: S.title, planned: start, project: S.project)
            try store.save(item, replacing: nil)
            try store.configure(.init(workRules: S.scoped))
            let draft = WeekScheduleDraft(changes: [item.id: next], reason: S.reason)
            let version = store.generation
            let other = PlanStore(home: home)
            if directoryChanged {
                try other.mergeSnapshot(.init(items: [], catalog: S.catalog(folder: S.other)), links: [], at: next)
            } else {
                try other.configure(.init(workRules: .init(excludedProjects: [S.project.id])))
            }
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: draft.changes, reason: draft.reason, version: version, omniEnabled: true)
            }
            for input in [draft, WeekScheduleDraft(selected: [item.id])] {
                #expect(throws: Problem.self) {
                    try store.reloadWeek(start: start, notes: .init(), draft: input, version: version, omniEnabled: true)
                }
                #expect(store.generation == version)
            }
            _ = try store.reloadWeek(start: start, notes: .init(), draft: .init(), version: version, omniEnabled: true)
            #expect(store.weeks.isEmpty && store.items == other.items)
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: draft.changes, reason: draft.reason, version: version, omniEnabled: true)
            }
        }
    }

    @Test("复盘快照保留整周，下周实时待办和 Apple 智能素材按工作范围取数")
    func archiveAndLiveOutput() throws {
        try isolated { store, _, start, next in
            try store.mergeSnapshot(.init(items: [], catalog: S.catalog()), links: [], at: start)
            let original = PlanItem(title: S.published, planned: start, project: S.excluded)
            let hidden = PlanItem(title: S.rehearsal, planned: next, project: S.excluded)
            let allowed = PlanItem(title: S.title, planned: next, project: S.project)
            for row in [original, hidden, allowed] { try store.save(row, replacing: nil) }
            try store.saveWeek(start: start, notes: .init(), version: store.generation)
            for rule in [S.scoped, S.rule] {
                try store.configure(.init(workRules: rule))
                let version = store.generation
                let options = WeekReportOptions(includeDetails: true, includeNextWeek: true)
                let report = try store.weekReport(start: start, version: version, omniEnabled: true)
                #expect(report.canReadSchedule(omniEnabled: true))
                #expect(report.canReadSchedule(omniEnabled: false) == !rule.requiresCatalog)
                let markdown = try report.make(options: options).markdown
                let writing = try report.writingMaterial(options: options)
                for result in [markdown, writing] {
                    #expect(result.contains(original.title) && result.contains(allowed.title))
                    #expect(!result.contains(hidden.title))
                }
                let offline = try store.weekReport(start: start, version: version, omniEnabled: false)
                let archive = try offline.make(options: .init(includeDetails: true))
                #expect(archive.markdown.contains(original.title))
                if rule.requiresCatalog {
                    #expect(throws: Problem.self) { try offline.make(options: options) }
                    #expect(throws: Problem.self) { try offline.writingMaterial(options: options) }
                } else {
                    #expect(try offline.make(options: options).markdown == markdown)
                }
            }
        }
    }

    @Test("混合来源同名项目按标识过滤，所有来源的跨周拖动均受截止日约束")
    func mixedSources() throws {
        let start = try WeekPolicy.decode(S.monday)
        let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        let limit = next.addingTimeInterval(-S.second)
        func sample(_ project: PlanFacet) -> [PlanItem] {
            let key = EntryKey(library: UUID(), document: UUID())
            return [
                PlanItem(title: S.title, planned: start, due: limit, project: project),
                PlanItem(title: S.title, origin: .markdown, planned: start, due: limit, key: key, project: project,
                         markdown: .init(line: PlanArchivePolicy.firstPosition, text: S.title, heading: nil)),
                PlanItem(title: S.title, origin: .omniFocus, planned: start, due: limit, project: project,
                         remoteID: project.id)
            ]
        }
        let keep = sample(S.project), omit = sample(S.excluded)
        let index = try WeekSchedule(items: keep + omit, start: start, workScope: S.rule)
        let allowed = Set(keep.map(\.id))
        let first = try index.preview(.init())
        #expect(first.selectable == allowed && Set(first.waiting.map(\.origin)) == Set(PlanOrigin.allCases))
        let session = UUID()
        let payload = WeekScheduleTransfer(session: session, task: try #require(keep.first?.id), from: start)
        let draft = try index.drop([payload], session: session, on: next, draft: .init(selected: allowed))
        #expect(try index.preview(draft).conflicts == allowed)
    }

    @Test("上限规模的全选和冲突明细按稳定任务 ID 生成")
    func largeBatch() throws {
        let start = try WeekPolicy.decode(S.monday)
        let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        let rows = (Int.zero..<PlanPolicy.maxItems).map { index in
            PlanItem(title: S.title, planned: start, due: index < S.allowed ? start : next,
                     project: index < PlanPolicy.maxRemote ? S.project : S.excluded)
        }
        let index = try WeekSchedule(items: rows, start: start, workScope: S.rule)
        let first = try index.preview(.init())
        #expect(first.selectable.count == PlanPolicy.maxRemote)
        let draft = try index.assigning(first.selectable, to: next, draft: .init(selected: first.selectable))
        let preview = try index.preview(draft)
        #expect(preview.changed.count == PlanPolicy.maxRemote && preview.waiting.isEmpty)
        #expect(preview.conflicts == Set(rows.prefix(S.allowed).map(\.id)))
    }
}
