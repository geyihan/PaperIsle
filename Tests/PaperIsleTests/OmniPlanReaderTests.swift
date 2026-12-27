import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 只读计划快照")
struct OmniPlanReaderTests {
    private typealias Script = OmniPlanReaderScript
    private enum Fixture {
        static let title = "带引号的临时任务 ' + 1"
        static let planned = Date(timeIntervalSince1970: 1_800_000_000)
        static let due = Date(timeIntervalSince1970: 1_800_086_400)
        static let completed = Date(timeIntervalSince1970: 1_800_003_600)
        static let revision: Int64 = 1_800_000_000_123
        static let history = "task1.0", historyChild = "child.0"
        static let schedules = #"""
            const Task = {
                RepetitionScheduleType: {Regularly:{}, FromCompletion:{}},
                AnchorDateKey: {PlannedDate:{}, DueDate:{}, DeferDate:{}}
            }
            const regular = {
                ruleString:'FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE,FR',
                scheduleType:Task.RepetitionScheduleType.Regularly,
                anchorDateKey:Task.AnchorDateKey.PlannedDate,
                catchUpAutomatically:true
            }
            planned.repetitionRule = regular
        """#
        static let completionSnapshot = #"""
        {"folderCount":0,"folders":[],"projectCount":0,"projects":[],"tagCount":0,"tags":[],
         "count":2,"items":[
          {"id":"a","title":"A","tags":[],"status":"open","project":null,
           "planned":null,"due":null,"completed":null,"parentID":null,"displayOnly":false},
          {"id":"b","title":"B","tags":[],"status":"open","project":null,
           "planned":null,"due":null,"completed":null,"parentID":"a","displayOnly":false}]}
        """#

        // Only the read-only expression is run. There is no application target
        // in the fixture. Accessing any excluded field fails the test.
        static let setup = #"""
        function run() {
            const team = {id:{primaryKey:'team'},name:'团队',parent:null}
            const client = {id:{primaryKey:'client'},name:'交付',parent:team}
            const unused = {id:{primaryKey:'unused'},name:'空文件夹',parent:team}
            const project = {
                name:'项目', id:{primaryKey:'project1'},
                parentFolder:client
            }
            const other = {name:'项目',id:{primaryKey:'project2'},parentFolder:null}
            const flattenedFolders = [team,client,unused]
            const flattenedProjects = [project,other]
            const parent = {name:'工作', id:{primaryKey:'tag0'}, parent:null}
            const tag = {name:'开发', id:{primaryKey:'tag1'}, parent:parent}
            const unusedTag = {name:'待核对',id:{primaryKey:'tag2'},parent:parent}
            const flattenedTags = [parent,tag,unusedTag]
            const projectRoot = {project:project}
            function item(id) {
                return {
                    id:{primaryKey:id}, name:"带引号的临时任务 ' + 1", project:null,
                    parent:null, containingProject:null, tags:[], completed:false,
                    dueDate:null, completionDate:null, dropDate:null,
                    get note(){ throw Error() }, get attachments(){ throw Error() },
                    get deferDate(){ throw Error() }, get effectivePlannedDate(){ throw Error() }
                }
            }
            const planned = item('task1')
            planned.containingProject = project
            planned.parent = projectRoot
            planned.tags = [parent,tag]
            planned.plannedDate = new Date(1800000000000)
            planned.dueDate = new Date(1800086400000)
            planned.completionDate = new Date(1800003600000)
            planned.completed = true
            const dropped = item('task2')
            dropped.dropDate = new Date()
            const inbox = item('task3')
            inbox.dueDate = new Date(1800086400000)
            const flattenedTasks = [projectRoot, planned, dropped, inbox]
        """#
    }

    private func mock(_ mutation: String = "") -> OmniPlanReader {
        OmniPlanReader {
            let source = Fixture.setup + "\n" + mutation + "\nreturn " + Script.query + "\n}"
            guard !source.contains("Application(") else { throw Problem("测试不能发出自动化命令。") }
            return try OmniFocusScript.run(Data("{}".utf8), source: source, outputLimit: Script.maxBytes)
        }
    }

    @Test("权限探测只观察接口，不读备注、附件或完整 API 定义，旧目录不能借用新权限")
    func capabilitiesAreObservations() async throws {
        let query = mock("""
            const app = {getTypeScriptDeclarations() { throw Error() }}
            planned.appendStringToNote = () => { throw Error() }
            """)
        let snapshot = try await query.readSnapshot()
        let observed = try #require(snapshot.catalog.capabilities)
        #expect(observed.planned == true && observed.declarations == true)
        #expect(observed.canAppend && !observed.supports(.drop))
        let empty = try await mock("flattenedTasks.length = 0").readSnapshot()
        #expect(empty.catalog.capabilities?.planned == nil)
        let legacy = try await OmniPlanReader { Data(Fixture.completionSnapshot.utf8) }.readSnapshot()
        #expect(legacy.catalog.capabilities == nil)
    }

    @Test("排除项目根任务，保持路径、日期、标签顺序及外部标识")
    func snapshot() async throws {
        let result = try await mock().read()
        #expect(result.map(\.id) == ["task1", "task2", "task3"])
        let first = try #require(result.first)
        #expect(first.title == Fixture.title)
        #expect(first.project == PlanFacet(id: "project1", path: ["团队", "交付", "项目"]))
        #expect(first.tags == [PlanFacet(id: "tag0", path: ["工作"]), PlanFacet(id: "tag1", path: ["工作", "开发"])])
        #expect(first.planned == Fixture.planned && first.due == Fixture.due && first.completed == Fixture.completed)
        #expect(result.map(\.status) == [.completed, .dropped, .open])
        let inbox = try #require(result.last)
        #expect(inbox.project == nil && inbox.planned == nil && inbox.due == Fixture.due)
        #expect(inbox.completed == nil && inbox.tags.isEmpty)
    }

    @Test("完整脚本通过默认数据库读取，拒绝授权或未打开数据库均不能覆盖旧结果")
    func envelope() async throws {
        let setup = #"""
        function simulate(database, denied) {
            function simulatedApp(bundleID) {
                if (bundleID !== '\#(OmniFocusScript.bundleID)') throw Error()
                if (denied) throw {errorNumber: -1743}
                return {
                    defaultDocument: {id: () => database},
                    evaluateJavascript: raw => {
                        // The system interpreter runs evaluated text in a separate scope.
                        return Function('flattenedTasks','flattenedFolders','flattenedProjects','flattenedTags','return ' + raw)([],[],[],[])
                    }
                }
            }
        """#
        let bridge = Script.source.replacingOccurrences(of: "Application(", with: "simulatedApp(")
        try #require(!bridge.contains("Application(") && bridge.contains("simulatedApp("))
        let script = setup + "\n" + bridge + "\nreturn run()\n}\n"
        func read(_ arguments: String) async throws -> [OmniPlanRecord] {
            let input = script + "function run() { return simulate(" + arguments + ") }"
            return try await OmniPlanReader {
                try OmniFocusScript.run(Data("{}".utf8), source: input, outputLimit: Script.maxBytes)
            }.read()
        }
        #expect(try await read("'demo', false").isEmpty)
        for (args, failure) in [("null, false", OmniPlanReader.Failure.unavailable),
                               ("'demo', true", OmniPlanReader.Failure.permission)] {
            do {
                _ = try await read(args)
                Issue.record("读取失败时不可接受空数据")
            } catch { #expect(error.localizedDescription == failure.message) }
        }
    }

    @Test("未使用标签和空项目保留完整路径，精确计划时间不丢失")
    func directoryChoicesAndDates() async throws {
        let first = try await mock().readSnapshot()
        let catalog = first.catalog
        #expect(catalog.tags == [
            .init(id: "tag0", path: ["工作"]),
            .init(id: "tag1", path: ["工作", "开发"]),
            .init(id: "tag2", path: ["工作", "待核对"])
        ])
        let projects = try catalog.projectFacets()
        #expect(projects == [.init(id: "project1", path: ["团队", "交付", "项目"]),
                             .init(id: "project2", path: ["项目"])])
        #expect(catalog.plannedDates == ["task1": Fixture.planned])
        #expect(catalog.displayOnly?.isEmpty == true)
        let empty = try await mock("flattenedTasks.length = 0").readSnapshot()
        #expect(empty.catalog.tags == catalog.tags)
        #expect(empty.catalog.plannedDates?.isEmpty == true)
        #expect(empty.catalog.completionStates?.isEmpty == true)
        let changed = try await mock("planned.plannedDate = new Date(1800000000123)").readSnapshot()
        #expect(changed.catalog.plannedDates?["task1"] == Date(timeIntervalSince1970: 1_800_000_000.123))
        #expect(throws: Problem.self) { try catalog.validate(records: changed.items) }
    }

    @Test("父任务的有效完成时间只补充未独立完成的子任务，放弃状态优先")
    func inheritedCompletion() async throws {
        let snapshot = try await mock(#"""
            function child(id) {
                const action = item(id)
                action.containingProject = project
                action.parent = planned
                action.effectiveCompletionDate = planned.completionDate
                flattenedTasks.push(action)
                return action
            }
            child('inherited')
            const earlier = child('earlier')
            earlier.completed = true
            earlier.completionDate = planned.plannedDate
            earlier.effectiveDropDate = planned.completionDate
            const explicit = child('explicitDrop')
            explicit.completed = true
            explicit.completionDate = planned.plannedDate
            explicit.dropDate = planned.completionDate
            child('discarded').dropDate = planned.plannedDate
            child('ancestorDropped').effectiveDropDate = planned.plannedDate
        """#).readSnapshot()
        let actions = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.id, $0) })
        #expect(actions["inherited"]?.status == .completed)
        #expect(actions["inherited"]?.completed == Fixture.completed)
        #expect(actions["earlier"]?.completed == Fixture.planned)
        for id in ["discarded", "ancestorDropped", "explicitDrop"] {
            #expect(actions[id]?.status == .dropped)
            #expect(actions[id]?.completed == nil)
        }
    }

    @Test("相同任务的历史实例、子任务和后续实例分别保留，修订时间精确到毫秒")
    func recurringOccurrences() async throws {
        typealias State = OmniCatalog.CompletionState
        let snapshot = try await mock(#"""
            planned.id.primaryKey = '\#(Fixture.history)'
            planned.repetitionRule = {}
            const pastChild = item('\#(Fixture.historyChild)')
            pastChild.parent = planned
            pastChild.containingProject = project
            pastChild.effectiveCompletionDate = planned.completionDate
            const next = item('task1')
            next.repetitionRule = planned.repetitionRule
            next.modified = new Date(\#(Fixture.revision))
            next.containingProject = project
            next.parent = projectRoot
            dropped.isPastOccurrence = true
            flattenedTasks.push(pastChild, next)
        """#).readSnapshot()
        let catalog = snapshot.catalog
        let states = try #require(catalog.completionStates)
        #expect(states[Fixture.history] == State(repeating: true, past: true, modified: nil))
        #expect(states[Fixture.historyChild] == State(repeating: false, past: true, modified: nil))
        #expect(catalog.parents[Fixture.historyChild] == Fixture.history)
        #expect(states["task1"] == State(repeating: true, past: false, modified: Fixture.revision))
        #expect(states["task2"]?.past == true)
        #expect(snapshot.items.last?.status == .open)
        let bytes = try JSONEncoder().encode(catalog)
        let restored = try JSONDecoder().decode(OmniCatalog.self, from: bytes)
        try restored.validate(records: snapshot.items)
        #expect(restored == catalog)
        var invalid = restored
        invalid.completionStates?[Fixture.history] = states["task1"]
        #expect(throws: Problem.self) { try invalid.validate(records: snapshot.items) }
        invalid.completionStates?[Fixture.history] = nil
        #expect(throws: Problem.self) { try invalid.validate(records: snapshot.items) }
        invalid.completionStates?["unrelated"] = states[Fixture.history]
        #expect(throws: Problem.self) { try invalid.validate(records: snapshot.items) }
    }

    @Test("旧版允许整批缺省，混合、残缺或越界的完成元数据拒绝整批读取")
    func validateCompletionStates() async throws {
        let legacy = try await OmniPlanReader { Data(Fixture.completionSnapshot.utf8) }.readSnapshot()
        #expect(legacy.catalog.completionStates == nil)
        let states = #","completionState":{"repeating":false,"past":false,"modified":null}"#
        let first = #""id":"a""#
        let partial = Fixture.completionSnapshot.replacingOccurrences(of: first, with: first + states)
        let key = #""displayOnly":false"#
        let complete = Fixture.completionSnapshot.replacingOccurrences(of: key, with: key + states)
        let current = try await OmniPlanReader { Data(complete.utf8) }.readSnapshot()
        #expect(current.catalog.completionStates?.count == current.items.count)
        for broken in [
            partial,
            complete.replacingOccurrences(of: states, with: #","completionState":null"#),
            complete.replacingOccurrences(of: #""past":false"#, with: #""past":0"#),
            complete.replacingOccurrences(of: #","modified":null"#, with: ""),
            complete.replacingOccurrences(of: #""modified":null"#, with: #""modified":-1"#),
            complete.replacingOccurrences(of: #""modified":null"#, with: #""modified":9223372036854775807"#)
        ] {
            await #expect(throws: Problem.self) { try await OmniPlanReader { Data(broken.utf8) }.readSnapshot() }
        }
    }

    @Test("同步固定周期、按完成后重复、基准日期和跳过选项，存档重开保持规则")
    func recurrenceRoundTrip() async throws {
        let snapshot = try await mock(Fixture.schedules + "\n" + #"""
            inbox.repetitionRule = {
                ruleString:'FREQ=MONTHLY;INTERVAL=3',
                scheduleType:Task.RepetitionScheduleType.FromCompletion,
                anchorDateKey:Task.AnchorDateKey.DueDate,
                catchUpAutomatically:false
            }
        """#).readSnapshot()
        let states = try #require(snapshot.catalog.completionStates)
        let fixed = OmniRepeatRule(frequency: .weekly, interval: 2, weekdays: [.mo, .we, .fr], catchUp: true)
        let relative = OmniRepeatRule(frequency: .monthly, interval: 3, schedule: .afterCompletion, anchor: .due)
        #expect(states["task1"]?.recurrence == fixed)
        #expect(states["task3"]?.recurrence == relative)
        #expect(states["task2"]?.repeating == false && states["task2"]?.recurrence == nil)
        let bytes = try JSONEncoder().encode(snapshot.catalog)
        let restored = try JSONDecoder().decode(OmniCatalog.self, from: bytes)
        try restored.validate(records: snapshot.items)
        #expect(restored == snapshot.catalog)
    }

    @Test("复杂规则、其他基准、超长字段和版本缺少属性仅限制当前任务的规则编辑")
    func opaqueRecurrences() async throws {
        let snapshot = try await mock(Fixture.schedules + "\n" + #"""
            const cases = [
                {ruleString:'FREQ=MONTHLY;BYDAY=2TU'},
                {ruleString:'FREQ=DAILY;COUNT=3'},
                {anchorDateKey:Task.AnchorDateKey.DeferDate},
                {scheduleType:{}},
                {ruleString:'FREQ=' + 'X'.repeat(\#(OmniRepeatRule.maxRuleLength))},
                {catchUpAutomatically:'false'},
                {ruleString:'FREQ=DAILY\nPRIVATE'}
            ]
            cases.forEach((fields, i) => {
                const row = item('unknown'+i)
                row.repetitionRule = Object.assign({},regular,fields)
                flattenedTasks.push(row)
            })
            inbox.repetitionRule = {get scheduleType(){ throw Error() }}
        """#).readSnapshot()
        let states = try #require(snapshot.catalog.completionStates)
        #expect(states["task1"]?.recurrence != nil)
        #expect(states["task3"]?.repeating == true && states["task3"]?.recurrence == nil)
        let unknown = states.filter { $0.key.hasPrefix("unknown") }
        #expect(unknown.count == 7)
        #expect(unknown.values.allSatisfy { $0.repeating && $0.recurrence == nil })
        let encoded = String(decoding: try JSONEncoder().encode(snapshot.catalog), as: UTF8.self)
        for excluded in ["2TU", "COUNT=", "PRIVATE"] { #expect(!encoded.contains(excluded)) }
    }

    @Test("旧快照缺规则可读，非法重复细节降级，重复标记和规则相互矛盾时拒绝")
    func recurrenceCompatibility() throws {
        typealias State = OmniCatalog.CompletionState
        let old = #"{"repeating":true,"past":false,"modified":null}"#
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(State.self, from: Data(old.utf8))
        #expect(legacy.repeating && legacy.recurrence == nil)
        for invalid in [#"{"ruleString":"FREQ=DAILY;COUNT=5","schedule":"regular","anchor":"due","catchUp":false}"#,
                        #"{"ruleString":"FREQ=YEARLY","schedule":"unsupported","anchor":"due","catchUp":false}"#,
                        "false", "[]"] {
            let row = old.dropLast() + ",\"recurrence\":" + invalid + "}"
            #expect(try decoder.decode(State.self, from: Data(row.utf8)) == legacy)
            let inconsistent = row.replacingOccurrences(of: #""repeating":true"#, with: #""repeating":false"#)
            #expect(throws: Problem.self) { try decoder.decode(State.self, from: Data(inconsistent.utf8)) }
        }
        let conflict = State(repeating: false, past: false, modified: nil, recurrence: OmniRepeatRule())
        #expect(throws: Problem.self) { try conflict.validate() }
    }

    @Test("换行、制表符、空白和首尾空格只归一化展示，标记对应任务不可写回")
    func displayOnlyNames() async throws {
        let snapshot = try await mock(#"""
            planned.name = "排查\n\n服务\t状态"
            dropped.name = ""
            inbox.name = " 会议 "
            flattenedTasks.push(item('clean'))
        """#).readSnapshot()
        #expect(snapshot.items.map(\.title) == ["排查 服务 状态", OmniCatalog.unnamedTask, "会议", Fixture.title])
        #expect(snapshot.catalog.displayOnly == Set(["task1", "task2", "task3"]))
        var invalid = snapshot.catalog
        invalid.displayOnly = ["other"]
        #expect(throws: Problem.self) { try invalid.validate(records: snapshot.items) }
        await #expect(throws: Problem.self) {
            try await mock("inbox.name = 'x'.repeat(\(PlanPolicy.maxTitle + 1))").readSnapshot()
        }
    }

    @Test("未使用标签的非法标识、重复路径、循环、缺少父级和超限都拒绝整批读取")
    func invalidTags() async {
        for mutation in [
            "flattenedTags.push(tag)",
            "flattenedTags.shift()",
            "flattenedTags.splice(1,1)",
            "unusedTag.name = tag.name",
            "unusedTag.name = ' '",
            "unusedTag.id.primaryKey = 'a/b'",
            "unusedTag.parent = unusedTag",
            "flattenedTags.length = \(OmniCatalog.maxTags + 1)"
        ] {
            await #expect(throws: Problem.self) { try await mock(mutation).readSnapshot() }
        }
    }

    @Test("任务缺少只读标记或目录标签计数错误时拒绝整批更新")
    func partialWritebackFields() async throws {
        let fixture = #"""
        {"folderCount":0,"folders":[],"projectCount":0,"projects":[],"tagCount":0,"tags":[],
         "count":1,"items":[{"id":"task","title":"标题","tags":[],"status":"open","project":null,
          "planned":null,"due":null,"completed":null,"parentID":null,"displayOnly":false}]}
        """#
        let reader = OmniPlanReader { Data(fixture.utf8) }
        #expect(try await reader.readSnapshot().catalog.displayOnly == [])
        for incomplete in [
            fixture.replacingOccurrences(of: #","displayOnly":false"#, with: ""),
            fixture.replacingOccurrences(of: #""displayOnly":false"#, with: #""displayOnly":null"#),
            fixture.replacingOccurrences(of: #""tagCount":0"#, with: #""tagCount":1"#)
        ] {
            let reader = OmniPlanReader { Data(incomplete.utf8) }
            await #expect(throws: Problem.self) { try await reader.readSnapshot() }
        }
    }

    @Test("空文件夹、无任务同名项目和父子任务按来源顺序保留，项目根不计作父任务")
    func projectTree() async throws {
        let snapshot = try await mock(#"""
            const child = item('child')
            child.containingProject = project
            child.parent = planned
            const leaf = item('leaf')
            leaf.containingProject = project
            leaf.parent = child
            flattenedTasks.push(child, leaf)
        """#).readSnapshot()
        let catalog = snapshot.catalog
        #expect(catalog.folders.map(\.id) == ["team", "client", "unused"])
        #expect(catalog.folders.last?.parentID == "team")
        #expect(catalog.projects == [
            .init(id: "project1", name: "项目", folderID: "client"),
            .init(id: "project2", name: "项目", folderID: nil)
        ])
        #expect(catalog.parents == ["child": "task1", "leaf": "child"])
        #expect(catalog.taskIDs == ["task1", "task2", "task3", "child", "leaf"])
        let empty = try await mock("flattenedTasks.length = 0").readSnapshot()
        #expect(empty.catalog.projects == catalog.projects && empty.catalog.folders == catalog.folders)
        #expect(empty.items.isEmpty && empty.catalog.taskIDs.isEmpty)
    }

    @Test("拒绝目录重复、悬空、循环、跨项目父子关系与缺失数据")
    func malformedCatalog() async {
        let mutations = [
            "flattenedProjects.push(project)",
            "flattenedFolders.push(team)",
            "unused.parent = unused",
            "unused.parent = {id:{primaryKey:'absent'}}",
            "other.parentFolder = {id:{primaryKey:'absent'}}",
            "other.name = '  '",
            "flattenedProjects.shift()",
            "inbox.parent = planned",
            "inbox.parent = dropped; dropped.parent = inbox",
            "inbox.parent = item('absent')",
            "planned.parent = {project:other}",
            "inbox.project = {id:{primaryKey:'absent'}}",
            "delete unused.parent",
            "delete other.parentFolder",
            "delete planned.parent",
            "flattenedFolders.length = \(OmniCatalog.maxFolders + 1)",
            "flattenedProjects.length = \(OmniCatalog.maxProjects + 1)"
        ]
        for mutation in mutations {
            await #expect(throws: Problem.self) { try await mock(mutation).readSnapshot() }
        }
    }

    @Test("缺失父标识或数目不符的目录回执不能当作空目录或根节点")
    func incompleteDirectory() async {
        let body = #"""
        {"count":0,"items":[],"folderCount":1,"folders":[{"id":"f","name":"资料","parentID":null}],
         "tagCount":0,"tags":[],"projectCount":1,"projects":[{"id":"p","name":"文档","folderID":null}]}
        """#
        for fragment in [#""tagCount":0,"#, #""tags":[],"#, #","parentID":null"#, #","folderID":null"#, #""folderCount":1,"#,
                         #""projectCount":1,"#, #"{"id":"p","name":"文档","folderID":null}"#] {
            let bytes = Data(body.replacingOccurrences(of: fragment, with: "").utf8)
            let reader = OmniPlanReader { bytes }
            await #expect(throws: Problem.self) { try await reader.readSnapshot() }
        }
    }

    @Test("多层动作可达层级上限，超限拒绝整批，过期副本不参与当前目录成员校验")
    func depthAndExpiredRows() async throws {
        let ids = (0...PlanPolicy.maxDepth).map { "task\($0)" }
        let items = ids.map { PlanItem(title: $0, origin: .omniFocus, remoteID: $0) }
        func catalog(_ count: Int) -> OmniCatalog {
            let active = Array(ids.prefix(count))
            let edges = Dictionary(uniqueKeysWithValues: zip(active.dropFirst(), active))
            return OmniCatalog(folders: [], projects: [], taskIDs: active, parents: edges)
        }
        #expect(throws: Problem.self) { try catalog(ids.count).validate(items: items) }
        let current = catalog(PlanPolicy.maxDepth)
        #expect(throws: Problem.self) { try current.validate(items: items) }
        var rows = items
        rows[PlanPolicy.maxDepth].missing = true
        rows.append(PlanItem(title: "本地任务"))
        try current.validate(items: rows)
    }

    @Test("读取前取消任务时不提交数据")
    func cancelledRead() async {
        let reader = OmniPlanReader { Data() }
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.read()
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }

    @Test("空库合法，未提供完成时间时不虚构日期")
    func dates() async throws {
        #expect(try await mock("flattenedTasks.length = 0").read().isEmpty)
        let result = try await mock("planned.completionDate = null; planned.plannedDate = null").read()
        let row = try #require(result.first)
        #expect(row.status == .completed && row.completed == nil && row.planned == nil)
    }

    @Test("通过系统管道传输大于旧任务回执上限的有效数据")
    func bulk() async throws {
        let count = 400
        let items = try await mock("for(let i=0;i<\(count);++i)flattenedTasks.push(item('n'+i))").read()
        #expect(items.count == count + 3)
        #expect(items.last?.id == "n\(count - 1)")
    }

    private static let extendedSetup = """
        const Task = {Status:{Available:{}}}, Tag = {Status:{OnHold:{},Active:{},Dropped:{}}}
        const Perspective = {Custom:{all:[{identifier:'view1', name:'优先处理'}]}}
        project.added = planned.plannedDate
        project.modified = planned.dueDate
        project.markReviewed = () => { throw Error() }
        project.repetitionRule = null
        project.reviewInterval = {steps:2, unit:'weeks'}
        project.completedByChildren = true
        project.lastReviewDate = planned.plannedDate
        project.nextReviewDate = planned.dueDate
        tag.status = Tag.Status.OnHold
        tag.allowsNextAction = false
        function extended(node) {
            Object.defineProperty(node,'deferDate',{value:null})
            node.taskStatus = Task.Status.Available
            node.added = planned.plannedDate
            node.effectiveDueDate = planned.dueDate
            node.effectiveDeferDate = planned.plannedDate
            node.completedByChildren = false
            return node
        }
        flattenedTasks.slice(1).forEach(extended)
        """

    @Test("万项扩展快照可读，继承截止日与延后日不覆盖自有日期")
    func extendedRows() async throws {
        let setup = Self.extendedSetup + "\n" + """
        flattenedTasks.length = 1
        for (let i=0; i<\(PlanPolicy.maxRemote); ++i) flattenedTasks.push(extended(item('n'+i)))
        """
        let result = try await mock(setup).readSnapshot()
        let catalog = result.catalog
        #expect(result.items.count == PlanPolicy.maxRemote)
        #expect(result.items.first?.due == nil && result.items.first?.planned == nil)
        let first = try #require(catalog.taskMeta?["n0"])
        #expect(first.deferDate == nil && first.effectiveDeferDate == Fixture.planned)
        #expect(first.addedAt == Fixture.planned && first.effectiveDueDate == Fixture.due)
        #expect(first.completedByChildren == false)
        #expect(catalog.tagMeta?["tag1"]?.status == .onHold)
        #expect(catalog.tagMeta?["tag1"]?.allowsNextAction == false)
        #expect(catalog.projects.first?.nativeReview == true)
        #expect(catalog.projects.first?.repeating == false)
        #expect(catalog.projects.first?.addedAt == Fixture.planned)
        #expect(catalog.projects.first?.revisionDate == Fixture.due)
        #expect(catalog.projects.first?.reviewInterval == .init(steps: 2, unit: .weeks))
        #expect(catalog.projects.first?.nextReviewDate == Fixture.due)
        #expect(catalog.perspectives?.first?.id == "view1")
        let data = try JSONEncoder().encode(catalog)
        #expect(try JSONDecoder().decode(OmniCatalog.self, from: data) == catalog)
    }

    @Test("未知回顾周期、损坏日期、标签状态与重复透视均拒绝")
    func invalidExtendedRows() async {
        for change in ["project.reviewInterval.unit='nonsense'", "project.reviewInterval.steps=0",
                       "inbox.added = new Date(NaN)", "tag.status = {}",
                       "Perspective.Custom.all.push(Perspective.Custom.all[0])"] {
            await #expect(throws: Problem.self) {
                try await mock(Self.extendedSetup + "\n" + change).readSnapshot()
            }
        }
    }

    @Test("路径循环、过多标签、数量上限和不可用日期均拒绝整批更新")
    func badInput() async {
        let failures = [
            "parent.parent = tag",
            "planned.tags = Array(\(PlanPolicy.maxTags + 1)).fill(tag)",
            "for(let i=0;i<\(PlanPolicy.maxRemote);++i)flattenedTasks.push(item('n'+i))",
            "planned.plannedDate = new Date(NaN)",
            "planned.completionDate = new Date(NaN)",
            "planned.completionDate = new Date(0); planned.completed = false",
            "planned.tags.push(tag)",
            "planned.id.primaryKey = 'x/y'"
        ]
        for mutation in failures { await #expect(throws: Problem.self) { try await mock(mutation).read() } }
    }

    @Test("拒绝重复标识或不一致路径，错误指出行号且不包含原文")
    func diagnostics() async {
        for mutation in ["inbox.id.primaryKey = 'task1'", "inbox.name = 'a'+String.fromCharCode(0)+'b'",
                         "inbox.tags = [{id:{primaryKey:'tag1'}, name:'另一个名字', parent:null}]"] {
            do {
                _ = try await mock(mutation).read()
                Issue.record("非法任务不应通过校验")
            } catch {
                #expect(error.localizedDescription.contains("第 3 条"))
                #expect(!error.localizedDescription.contains(Fixture.title))
            }
        }
    }

    @Test("缺项、越界、权限拒绝与异常回执均不得被解读为空库")
    func malformedReply() async {
        for reply in ["", "[]", #"{"items":[]}"#, #"{"count":1,"items":[]}"#,
                      #"{"count":1,"items":[{"id":"id","title":"标题","tags":[],"status":"open"}]}"#,
                      #"{"failure":"permission","count":0,"items":[]}"#,
                      #"{"failure":"permission"}"#, #"{"failure":"unknown"}"#,
                      #"{"count":-1,"items":[]}"#, #"{"count":\#(PlanPolicy.maxRemote + 1),"items":[]}"#] {
            let reader = OmniPlanReader { Data(reply.utf8) }
            await #expect(throws: Problem.self) { try await reader.read() }
        }
        let oversized = OmniPlanReader { Data(count: Script.maxBytes + 1) }
        await #expect(throws: Problem.self) { try await oversized.read() }
    }
}
