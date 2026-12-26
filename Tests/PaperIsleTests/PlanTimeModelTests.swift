import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("共享时间模型、Schema 7/8 与 OmniFocus 扩展元数据")
struct PlanTimeModelTests {
    private let calendar = PlanPolicy.calendar
    private let baseDay = Date(timeIntervalSince1970: 1_800_000_000)

    private func isolated(_ run: @MainActor (PlanStore, URL, URL) throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await MainActor.run {
            try run(PlanStore(home: root), root, root.appending(path: PlanArchivePolicy.file))
        }
    }

    private func readSchema(_ file: URL) throws -> Int {
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        let dict = try #require(obj as? [String: Any])
        return try #require(dict["schema"] as? Int)
    }

    @Test("PlanClock 校验边界、跨时区墙上时刻稳定，命中夏令时跳变与折返返回 nil")
    func planClockAndDST() throws {
        let morning = PlanClock(hour: 9, minute: 30)
        try morning.validate()
        #expect(morning.label == "09:30")
        #expect(morning < PlanClock(hour: 10, minute: 0))

        for bad in [PlanClock(hour: -1, minute: 0), PlanClock(hour: 24, minute: 0),
                    PlanClock(hour: 9, minute: -1), PlanClock(hour: 9, minute: 60)] {
            #expect(throws: Problem.self) { try bad.validate() }
        }

        let ny = try #require(TimeZone(identifier: "America/New_York"))
        let sh = try #require(TimeZone(identifier: "Asia/Shanghai"))
        var nyCal = Calendar(identifier: .gregorian)
        nyCal.timeZone = ny

        // 2026-03-08 02:00 jumps to 03:00 in America/New_York (spring-forward gap).
        let springDay = try #require(nyCal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        #expect(PlanClock(hour: 2, minute: 30).exactDate(on: springDay, in: ny) == nil)
        let normalSpring = try #require(PlanClock(hour: 9, minute: 30).exactDate(on: springDay, in: ny))
        #expect(PlanClock(date: normalSpring, in: ny) == morning)

        // 2026-11-01 01:00–01:59 occurs twice in America/New_York (fall-back fold).
        let fallDay = try #require(nyCal.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12)))
        #expect(PlanClock(hour: 1, minute: 30).exactDate(on: fallDay, in: ny) == nil)
        #expect(PlanClock(hour: 10, minute: 0).exactDate(on: fallDay, in: ny) != nil)

        // Civil clock stays 09:30 in any target time zone without drifting.
        let shInstant = try #require(morning.exactDate(on: springDay, in: sh))
        #expect(PlanClock(date: shInstant, in: sh) == morning)
    }

    @Test("PlanItem 新字段与 PlanCapacitySettings 严格校验范围与互斥约束")
    func validationBounds() throws {
        let day = calendar.startOfDay(for: baseDay)
        var item = PlanItem(title: "估时任务", planned: day, original: day)
        item.plannedClock = PlanClock(hour: 14, minute: 15)
        item.estimatedMinutes = 90
        item.durationDays = 3
        item.actualMinutes = 45
        try item.validate()

        var clockWithoutDay = item
        clockWithoutDay.planned = nil
        #expect(throws: Problem.self) { try clockWithoutDay.validate() }

        var badEst = item
        badEst.estimatedMinutes = 0
        #expect(throws: Problem.self) { try badEst.validate() }
        badEst.estimatedMinutes = 14_401
        #expect(throws: Problem.self) { try badEst.validate() }

        var badDuration = item
        badDuration.durationDays = 0
        #expect(throws: Problem.self) { try badDuration.validate() }
        badDuration.durationDays = 366
        #expect(throws: Problem.self) { try badDuration.validate() }

        var milestoneWithDuration = item
        milestoneWithDuration.milestone = true
        #expect(throws: Problem.self) { try milestoneWithDuration.validate() }
        milestoneWithDuration.durationDays = nil
        try milestoneWithDuration.validate()

        var settings = PlanCapacitySettings()
        try settings.validate()
        settings.workdayEnd = settings.workdayStart
        #expect(throws: Problem.self) { try settings.validate() }
        settings = PlanCapacitySettings()
        settings.defaultBlockMinutes = 25
        #expect(throws: Problem.self) { try settings.validate() }
        settings = PlanCapacitySettings()
        settings.dailyWorkMinutes = 30
        #expect(throws: Problem.self) { try settings.validate() }
    }

    @Test("Schema 7/8 按需升级、拒绝篡改降级、OmniFocus 白名单与依赖环路校验")
    func schemaUpgradeDowngradeAndDependencies() async throws {
        let day = calendar.startOfDay(for: baseDay)
        try await isolated { store, home, file in
            let plain = PlanItem(title: "普通任务", planned: day)
            try store.save(plain, replacing: nil)
            #expect(try readSchema(file) == PlanArchivePolicy.legacy)

            var timed = try #require(store.items.first)
            timed.plannedClock = PlanClock(hour: 10, minute: 0)
            timed.estimatedMinutes = 60
            try store.save(timed, replacing: store.items.first)
            #expect(try readSchema(file) == PlanArchivePolicy.scheduledSchema)

            // Tampering schema down to outlineSchema (5) must be rejected.
            let raw = try Data(contentsOf: file)
            var json = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            json["schema"] = PlanArchivePolicy.outlineSchema
            let downgraded = try JSONSerialization.data(withJSONObject: json)
            try downgraded.write(to: file, options: .atomic)
            let tampered = PlanStore(home: home)
            #expect(tampered.issue != nil)

            // Restore valid schema 7 file and verify reload.
            try raw.write(to: file, options: .atomic)
            let restored = PlanStore(home: home)
            #expect(restored.issue == nil)
            #expect(restored.items.first?.plannedClock == PlanClock(hour: 10, minute: 0))
            #expect(restored.items.first?.estimatedMinutes == 60)

            // Dependency DAG validation & cycle rejection.
            let second = PlanItem(title: "后置任务", planned: day)
            let third = PlanItem(title: "第三步", planned: day)
            try restored.save(second, replacing: nil)
            try restored.save(third, replacing: nil)
            let a = try #require(restored.items.first { $0.id == plain.id })
            let b = try #require(restored.items.first { $0.id == second.id })
            let c = try #require(restored.items.first { $0.id == third.id })

            let dep1 = PlanDependency(predecessorID: a.id, successorID: b.id)
            let dep2 = PlanDependency(predecessorID: b.id, successorID: c.id)
            try restored.saveDependencies([dep1, dep2], version: restored.generation)
            #expect(restored.dependencies.count == 2)

            // Reject self-loop, duplicate edge, non-zero lag, and 3-cycle.
            #expect(throws: Problem.self) {
                try restored.saveDependencies([PlanDependency(predecessorID: a.id, successorID: a.id)],
                                              version: restored.generation)
            }
            #expect(throws: Problem.self) {
                try restored.saveDependencies([dep1, PlanDependency(predecessorID: a.id, successorID: b.id)],
                                              version: restored.generation)
            }
            #expect(throws: Problem.self) {
                try restored.saveDependencies([PlanDependency(predecessorID: a.id, successorID: b.id, lagDays: 1)],
                                              version: restored.generation)
            }
            #expect(throws: Problem.self) {
                try restored.saveDependencies([dep1, dep2, PlanDependency(predecessorID: c.id, successorID: a.id)],
                                              version: restored.generation)
            }

            // Deleting a node prunes dangling dependencies automatically.
            try restored.remove(b)
            #expect(restored.dependencies.isEmpty)

            // Sync with extended catalog upgrades to schema 8 and enforces OmniFocus save whitelist.
            let proj = OmniCatalog.Project(id: "p1", name: "交付", folderID: nil, status: .active,
                                           dueDate: day, sequential: true)
            let meta = OmniCatalog.TaskMeta(estimatedMinutes: 45, deferDate: nil, flagged: true,
                                            availability: .available, sequential: false)
            let record = OmniPlanRecord(id: "r1", title: "外部任务",
                                        project: PlanFacet(id: "p1", path: ["交付"]),
                                        tags: [], planned: day, due: nil, completed: nil, status: .open)
            let catalog = OmniCatalog(folders: [], projects: [proj], taskIDs: ["r1"], parents: [:],
                                      tags: [], plannedDates: ["r1": day], displayOnly: [],
                                      completionStates: ["r1": .init(repeating: false, past: false, modified: nil)],
                                      taskMeta: ["r1": meta])
            try restored.mergeSnapshot(OmniSnapshot(items: [record], catalog: catalog), links: [], at: day)
            #expect(try readSchema(file) == PlanArchivePolicy.syncedScheduledSchema)

            let remote = try #require(restored.items.first { $0.remoteID == "r1" })
            var allowedEdit = remote
            allowedEdit.plannedClock = PlanClock(hour: 11, minute: 0)
            allowedEdit.durationDays = 2
            allowedEdit.actualMinutes = 30
            try restored.save(allowedEdit, replacing: remote)

            let updatedRemote = try #require(restored.items.first { $0.remoteID == "r1" })
            #expect(updatedRemote.plannedClock == PlanClock(hour: 11, minute: 0))
            #expect(updatedRemote.durationDays == 2 && updatedRemote.actualMinutes == 30)

            var forbiddenEdit = updatedRemote
            forbiddenEdit.estimatedMinutes = 90
            #expect(throws: Problem.self) { try restored.save(forbiddenEdit, replacing: updatedRemote) }
        }
    }

    @Test("OmniPlanReader 读取项目状态/截止/顺序（排除单动作清单）与任务时长/推迟/可用性，拒绝未知状态")
    func omniReaderExtendedMetadata() async throws {
        func runMock(_ body: String) async throws -> OmniSnapshot {
            let script = #"""
            function run() {
                const Project = { Status: { Active: {}, OnHold: {}, Done: {}, Dropped: {} } }
                const Task = {
                    Status: { Available: {}, Next: {}, Blocked: {}, DueSoon: {}, Overdue: {}, Completed: {}, Dropped: {} },
                    RepetitionScheduleType: { Regularly: {}, FromCompletion: {} },
                    AnchorDateKey: { PlannedDate: {}, DueDate: {}, DeferDate: {} }
                }
                const flattenedFolders = []
                const flattenedTags = []
                const seqProj = {
                    id: { primaryKey: 'p_seq' }, name: '顺序项目', parentFolder: null,
                    status: Project.Status.Active, dueDate: new Date(1800086400000),
                    sequential: true, containsSingletonActions: false
                }
                const singleProj = {
                    id: { primaryKey: 'p_single' }, name: '杂项清单', parentFolder: null,
                    status: Project.Status.OnHold, dueDate: null,
                    sequential: true, containsSingletonActions: true
                }
                const flattenedProjects = [seqProj, singleProj]
                const t1 = {
                    id: { primaryKey: 't1' }, name: '任务一', project: null, parent: null,
                    containingProject: seqProj, tags: [], completed: false,
                    plannedDate: new Date(1800000000000), dueDate: null, completionDate: null,
                    dropDate: null, deferDate: new Date(1800086400000),
                    estimatedMinutes: 45.4, flagged: true, taskStatus: Task.Status.Blocked,
                    sequential: true
                }
                const t2 = {
                    id: { primaryKey: 't2' }, name: '任务二', project: null, parent: null,
                    containingProject: singleProj, tags: [], completed: false,
                    plannedDate: null, dueDate: null, completionDate: null,
                    dropDate: null, deferDate: null,
                    estimatedMinutes: 0, flagged: false, taskStatus: Task.Status.Available,
                    sequential: false
                }
                const flattenedTasks = [t1, t2]
                \#(body)
                return \#(OmniPlanReaderScript.query)
            }
            """#
            return try await OmniPlanReader {
                try OmniFocusScript.run(Data("{}".utf8), source: script, outputLimit: OmniPlanReaderScript.maxBytes)
            }.readSnapshot()
        }

        let snapshot = try await runMock("")
        let seq = try #require(snapshot.catalog.projects.first { $0.id == "p_seq" })
        let single = try #require(snapshot.catalog.projects.first { $0.id == "p_single" })
        #expect(seq.status == .active && seq.dueDate == Date(timeIntervalSince1970: 1_800_086_400) && seq.sequential == true)
        // Singleton action list must force sequential == false.
        #expect(single.status == .onHold && single.dueDate == nil && single.sequential == false)

        let meta1 = try #require(snapshot.catalog.taskMeta?["t1"])
        #expect(meta1.estimatedMinutes == 45)
        #expect(meta1.deferDate == Date(timeIntervalSince1970: 1_800_086_400))
        #expect(meta1.flagged == true && meta1.availability == .blocked && meta1.sequential == true)

        let meta2 = try #require(snapshot.catalog.taskMeta?["t2"])
        #expect(meta2.estimatedMinutes == nil && meta2.availability == .available)

        // Unknown Task.Status, unknown Project.Status, and negative estimatedMinutes must fail.
        for bad in [
            "t1.taskStatus = {}",
            "seqProj.status = {}",
            "t1.estimatedMinutes = -5"
        ] {
            await #expect(throws: Problem.self) { _ = try await runMock(bad) }
        }
    }
}
