import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目分节归档、授权与执行实例")
struct ProjectHeadingArchiveTests {
    private typealias Policy = PlanArchivePolicy
    private typealias Remote = ActionFixture
    private struct Header: Decodable { let schema: Int }
    private enum ArchiveKey {
        static let preferences = "preferences"
        static let schema = "schema"
    }
    private enum F {
        static let project = "阅读计划", other = "自习计划", task = "阅读手册", second = "整理笔记"
        static let section = "预习", renamed = "复习", source = "reading", history = "reading.0"
        static let prefixedRemoteID = PlanPolicy.localPrefix + source
    }

    private func isolated(_ run: (PlanStore, PlanItem, URL, URL) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let item = PlanItem(title: F.task, project: try .local(F.project))
        try store.save(item, replacing: nil)
        try run(store, item, home.appending(path: Policy.file), home.appending(path: PlanHeadingUpgradeBackup.file))
    }

    private func schema(_ file: URL) throws -> Int {
        try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema
    }

    private func create(_ item: PlanItem, in store: PlanStore, enabled: Bool = false) throws {
        try store.editHeading(.create(F.section, member: item.reviewIdentity), for: item,
                              version: store.generation, omniEnabled: enabled)
    }

    @Test("首次分节保留原档，改名不改任务，清空分节回到原格式")
    func migration() throws {
        try isolated { store, item, file, backup in
            let original = try Data(contentsOf: file)
            let oldSchema = try schema(file)
            try create(item, in: store)
            let disk = PlanStore(home: store.reportHome)
            let section = try #require(disk.preferences.projectHeadings?.heading(for: item))
            #expect(disk.issue == nil && disk.items == [item] && section.title == F.section)
            #expect(try schema(file) == Policy.headingSchema)
            try disk.editHeading(.rename(section.id, F.renamed), for: item, version: disk.generation, omniEnabled: false)
            store.reload()
            #expect(store.preferences.projectHeadings?.heading(for: item)?.title == F.renamed)
            try store.editHeading(.delete(section.id), for: item, version: store.generation, omniEnabled: false)
            disk.reload()
            #expect(disk.issue == nil && disk.items == [item] && disk.preferences.projectHeadings == nil)
            #expect(try schema(file) == oldSchema)
            try create(item, in: disk)
            #expect(try Data(contentsOf: backup) == original)
        }
    }

    @Test("备份位置冲突时不改写归档，也不更新内存版本")
    func backupConflict() throws {
        try isolated { store, item, file, backup in
            let bytes = try Data(contentsOf: file), version = store.generation
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try create(item, in: store) }
            #expect(try Data(contentsOf: file) == bytes)
            #expect(store.generation == version && store.preferences.projectHeadings == nil)
        }
    }

    @Test("拒绝普通配置绕过分节校验，磁盘含悬空成员或伪造旧格式时只读保留")
    func invalidAssociations() throws {
        try isolated { store, item, file, _ in
            let oldSchema = try schema(file)
            try create(item, in: store)
            let valid = try Data(contentsOf: file)
            var forged = store.preferences
            let projectID = try #require(item.project?.id)
            forged.projectHeadings = try ProjectHeadings().applying(.create(F.section, member: UUID()), in: projectID)
            #expect(throws: Problem.self) { try store.configure(forged) }
            #expect(try Data(contentsOf: file) == valid)
            let original = try #require(try JSONSerialization.jsonObject(with: valid) as? [String: Any])
            var badMember = original, badSchema = original
            badMember[ArchiveKey.preferences] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(forged))
            badSchema[ArchiveKey.schema] = oldSchema
            for candidate in [badMember, badSchema] {
                let bytes = try JSONSerialization.data(withJSONObject: candidate)
                try bytes.write(to: file, options: .atomic)
                let disk = PlanStore(home: store.reportHome)
                #expect(disk.issue != nil)
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
    }

    @Test("旧版备份失败后重试，保留成功升级前最近一次任务修改")
    func backupAfterRetry() throws {
        try isolated { store, item, file, backup in
            let blocked = store.reportHome.appending(path: PlanGoalUpgradeBackup.file)
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try create(item, in: store) }
            #expect(!FileManager.default.fileExists(atPath: backup.path))
            try FileManager.default.removeItem(at: blocked)
            try store.save(PlanItem(title: F.second), replacing: nil)
            let latest = try Data(contentsOf: file)
            try create(item, in: store)
            #expect(try Data(contentsOf: backup) == latest)
        }
    }

    @Test("关闭的项目和历史任务只读，目录短时缺失保留空分节，清除副本时移除")
    func remoteDirectory() throws {
        let task = Remote.item(F.source)
        let project = Remote.facet
        let closed = OmniCatalog(folders: [], projects: [
            .init(id: project.id, name: project.name, folderID: nil, status: .done)
        ], taskIDs: [F.source], parents: [:])
        let directory = ProjectHeadingDirectory(catalog: closed)
        #expect(!directory.permits(task, omniEnabled: true))
        let past = Remote.item(F.history)
        let inherited = Remote.catalog([past, task], parents: [F.source: F.history])
        #expect(!ProjectHeadingDirectory(catalog: inherited).permits(task, omniEnabled: true))
        let headings = try ProjectHeadings().applying(.create(F.section, member: nil), in: project.id)
        let temporarilyEmpty = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:])
        #expect(try headings.retainingTasks([], catalog: temporarilyEmpty) == headings)
        #expect(try headings.retainingTasks([], catalog: nil) == nil)
    }

    @Test("同名远端项目的标识含本机前缀，目录暂缺和删除最后一项本机任务仍保留其空分节")
    func prefixedRemoteProject() throws {
        try isolated { store, local, file, _ in
            let id = F.prefixedRemoteID
            let catalog = OmniCatalog(folders: [], projects: [
                .init(id: id, name: F.project, folderID: nil)
            ], taskIDs: [], parents: [:])
            let empty = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:])
            let available = OmniSnapshot(items: [], catalog: catalog)
            try store.mergeSnapshot(available, links: [])
            try create(local, in: store, enabled: true)
            try store.editHeading(.create(F.section, member: nil), in: id,
                                  version: store.generation, omniEnabled: true)
            let remote = try #require(store.preferences.projectHeadings?.headings(in: id).first)
            #expect(remote.members.isEmpty)

            try store.mergeSnapshot(.init(items: [], catalog: empty), links: [])
            #expect(store.preferences.projectHeadings?.heading(for: local)?.title == F.section)
            #expect(store.preferences.projectHeadings?.headings(in: id) == [remote])
            try store.remove(local)
            #expect(store.preferences.projectHeadings?.headings == [remote])
            #expect(try schema(file) == Policy.syncedHeadingSchema)

            let disk = PlanStore(home: store.reportHome)
            #expect(disk.issue == nil && disk.preferences.projectHeadings?.headings == [remote])
            try disk.mergeSnapshot(available, links: [])
            #expect(disk.preferences.projectHeadings?.headings(in: id) == [remote])
            #expect(try disk.clearRemote())
            store.reload()
            #expect(store.issue == nil && store.preferences.projectHeadings == nil && store.catalog == nil)
        }
    }

    @Test("工作范围、窗口版本和磁盘状态都必须匹配")
    func staleOrRestricted() throws {
        try isolated { store, item, file, backup in
            var restricted = store.preferences
            restricted.workScope = .init(excludedProjects: [try #require(item.project?.id)])
            let old = store.generation
            try store.configure(restricted)
            #expect(throws: Problem.self) { try create(item, in: store) }
            try store.configure(.init())
            #expect(throws: Problem.self) {
                try store.editHeading(.create(F.section, member: nil), for: item, version: old, omniEnabled: false)
            }
            let other = PlanStore(home: store.reportHome)
            try other.save(PlanItem(title: F.second), replacing: nil)
            let latest = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try create(item, in: store) }
            #expect(try Data(contentsOf: file) == latest)
            #expect(!FileManager.default.fileExists(atPath: backup.path))
        }
    }

    @Test("拒绝跨项目与伪造成员，改组移除旧归属，删除最后一项释放分节")
    func membership() throws {
        try isolated { store, item, file, _ in
            let other = PlanItem(title: F.task, project: try .local(F.other))
            let sibling = PlanItem(title: F.second, project: item.project)
            try store.save(other, replacing: nil)
            try store.save(sibling, replacing: nil)
            try create(item, in: store)
            let section = try #require(store.preferences.projectHeadings?.heading(for: item))
            let bytes = try Data(contentsOf: file), version = store.generation
            #expect(throws: Problem.self) {
                try store.editHeading(.assign(other.reviewIdentity, to: section.id), for: other,
                                      version: version, omniEnabled: false)
            }
            #expect(throws: Problem.self) {
                try store.editHeading(.assign(sibling.reviewIdentity, to: section.id), for: item,
                                      version: version, omniEnabled: false)
            }
            #expect(try Data(contentsOf: file) == bytes)
            var moved = item
            moved.project = other.project
            try store.save(moved, replacing: item)
            let disk = PlanStore(home: store.reportHome)
            #expect(disk.preferences.projectHeadings?.heading(for: item) == nil)
            #expect(disk.preferences.projectHeadings?.heading(for: moved) == nil)
            #expect(disk.preferences.projectHeadings?.headings(in: section.projectID).first?.id == section.id)
            try disk.remove(sibling)
            store.reload()
            #expect(store.preferences.projectHeadings == nil && store.items.contains(moved))
        }
    }

    private func snapshot(_ ids: [String], repeating: Bool = false) -> OmniSnapshot {
        var catalog = Remote.catalog(ids.map(Remote.item))
        let records = ids.map { id in
            let past = id == F.history
            if repeating { catalog.completionStates?[id] = .init(repeating: true, past: past, modified: nil) }
            return OmniPlanRecord(id: id, title: F.task, project: Remote.facet, tags: [], planned: nil,
                                  due: nil, completed: past ? Remote.now : nil, status: past ? .completed : .open)
        }
        return OmniSnapshot(items: records, catalog: catalog)
    }

    @Test("重复执行保留历史实例归属，清除外部副本仅保留本机项目分节")
    func occurrencesAndCleanup() throws {
        try isolated { store, local, file, backup in
            try store.mergeSnapshot(snapshot([F.source], repeating: true), links: [])
            let task = try #require(store.items.first { $0.remoteID == F.source })
            let original = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try create(task, in: store) }
            try create(task, in: store, enabled: true)
            #expect(try schema(file) == Policy.syncedHeadingSchema)
            #expect(try Data(contentsOf: backup) == original)
            try create(local, in: store, enabled: true)
            try store.mergeSnapshot(snapshot([F.source, F.history], repeating: true), links: [])
            let disk = PlanStore(home: store.reportHome)
            let active = try #require(disk.items.first { $0.remoteID == F.source })
            let past = try #require(disk.items.first { $0.remoteID == F.history })
            #expect(active.reviewIdentity != task.reviewIdentity && past.reviewIdentity == task.reviewIdentity)
            #expect(disk.preferences.projectHeadings?.heading(for: active) == nil)
            #expect(disk.preferences.projectHeadings?.heading(for: past)?.title == F.section)
            #expect(!disk.headingDirectory.permits(past, omniEnabled: true))
            #expect(throws: Problem.self) { try create(past, in: disk, enabled: true) }
            #expect(try disk.clearRemote())
            store.reload()
            #expect(store.issue == nil && store.items == [local])
            #expect(store.preferences.projectHeadings?.heading(for: local)?.title == F.section)
            #expect(store.preferences.projectHeadings?.headings(in: Remote.facet.id).isEmpty == true)
            #expect(try schema(file) == Policy.headingSchema)
        }
    }

    @Test("空项目可以提前分节，项目操作不能替任务授权，关闭扩展或排除项目时拒绝")
    func emptyProject() throws {
        try isolated { store, local, file, _ in
            try store.mergeSnapshot(snapshot([]), links: [])
            let id = Remote.facet.id
            let revision = store.generation
            let create = ProjectHeadings.Edit.create(F.section, member: nil)
            #expect(throws: Problem.self) {
                try store.editHeading(create, in: id, version: revision, omniEnabled: false)
            }
            try store.editHeading(create, in: id, version: revision, omniEnabled: true)
            let disk = PlanStore(home: store.reportHome)
            let row = try #require(disk.preferences.projectHeadings?.headings(in: id).first)
            #expect(row.members.isEmpty && disk.items == [local])
            let bytes = try Data(contentsOf: file)
            #expect(throws: Problem.self) {
                try store.editHeading(.assign(local.reviewIdentity, to: row.id), in: id,
                                      version: store.generation, omniEnabled: true)
            }
            #expect(throws: Problem.self) {
                try store.editHeading(.create(F.second, member: local.reviewIdentity), in: id,
                                      version: store.generation, omniEnabled: true)
            }
            #expect(throws: Problem.self) {
                try store.editHeading(.delete(row.id), in: id, version: revision, omniEnabled: true)
            }
            #expect(try Data(contentsOf: file) == bytes)
            var preferences = store.preferences
            preferences.workScope = .init(excludedProjects: [id])
            try store.configure(preferences)
            #expect(throws: Problem.self) {
                try store.editHeading(.delete(row.id), in: id, version: store.generation, omniEnabled: true)
            }
            preferences.workScope = .init()
            try store.configure(preferences)
            try store.editHeading(.delete(row.id), in: id, version: store.generation, omniEnabled: true)
            #expect(store.preferences.projectHeadings == nil && store.items == [local])
        }
    }

    @Test("暂时失联保留分节，清理再撤销可找回原归属")
    func undoMissing() throws {
        try isolated { store, _, _, _ in
            try store.mergeSnapshot(snapshot([F.source]), links: [])
            let task = try #require(store.items.first { $0.remoteID == F.source })
            try create(task, in: store, enabled: true)
            try store.mergeSnapshot(snapshot([]), links: [])
            let before = try #require(store.preferences.projectHeadings)
            #expect(before.heading(for: task)?.title == F.section)
            let review = try OmniMissingCleanup.Review(items: store.items, weeks: store.weeks,
                                                       links: store.taskLinks.items, version: store.generation)
            let token = try store.cleanMissing(review.preview(selection: [task.id]))
            #expect(store.preferences.projectHeadings?.heading(for: task) == nil)
            try store.undoMissing(token)
            let disk = PlanStore(home: store.reportHome)
            #expect(disk.issue == nil && disk.preferences.projectHeadings == before)
        }
    }
}
