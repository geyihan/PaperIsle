import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 单项写回与冲突保护")
struct OmniTaskWriterTests {
    private enum Fixture {
        static let rules = #"""
        const S = Task.RepetitionScheduleType = {Regularly:'fixed', FromCompletion:'relative'}
        const A = Task.AnchorDateKey = {PlannedDate:'plan', DueDate:'deadline'}
        Task.RepetitionRule = function(text, legacy, schedule, anchor, skip) {
            if (legacy !== null || !schedule || !anchor || typeof skip !== 'boolean') throw Error()
            this.ruleString = text
            this.scheduleType = schedule
            this.anchorDateKey = anchor
            this.catchUpAutomatically = skip
        }
        const countBefore = flattenedTasks.length
        """#
        static let weekly = OmniRepeatRule(frequency: .weekly, interval: 2, weekdays: [.fr, .mo], catchUp: true)
        static let relative = OmniRepeatRule(interval: 3, schedule: .afterCompletion, anchor: .due)
        static let original = Date(timeIntervalSince1970: 1_800_000_000)
        static let next = Date(timeIntervalSince1970: 1_800_086_400)
        static let title = "原文 ' + 1; `${x}` \"); throw Error(); //"
        static let note = "第一行\n原样回链 paperisle://task/quote \\\\ \" `"
        static let before = OmniTaskValues(title: "子项", projectID: nil, parentID: "parent",
                                           tagIDs: ["b", "a"], planned: original, due: nil, completed: false)
        static let mock = #"""
        function FakeApp(bundleID) {
            return {
                defaultDocument: {id: () => "sandbox"},
                evaluateJavascript: expression => {
                    const flattenedProjects = [], flattenedTasks = [], flattenedTags = []
                    const inbox = {ending:{}}
                    const Tag = {Status:{Dropped:'dropped'}}
                    const obj = value => ({primaryKey:value})
                    function moveTasks(list, target) {
                        for (const t of list) {
                            if (!target || target === inbox.ending) {
                                t.containingProject = null
                                t.parent = null
                            } else if (target.task) {
                                t.containingProject = target
                                t.parent = target.task
                            } else {
                                t.containingProject = target.containingProject
                                t.parent = target
                            }
                        }
                    }
                    function Task(name, target) {
                        this.id = obj('created')
                        this.name = name
                        this.project = null
                        this.dueDate = this.plannedDate = this.dropDate = this.repetitionRule = null
                        this.completed = this.hasChildren = false
                        this.tags = []
                        this.note = ''
                        this.markComplete = () => { this.completed = true }
                        this.markIncomplete = () => { this.completed = false }
                        this.addTags = tags => { this.tags.push(...tags) }
                        this.removeTags = tags => { this.tags = this.tags.filter(tag => !tags.includes(tag)) }
                        moveTasks([this], target)
                        flattenedTasks.push(this)
                    }
                    for (const name of ['p1','p2']) {
                        const project = {id:obj(name),name:'同名项目',dropDate:null,completed:false}
                        project.task = new Task(name)
                        project.task.project = project.task.containingProject = project
                        flattenedProjects.push(project)
                    }
                    for (const tag of ['a','b','c']) {
                        flattenedTags.push({name:'同名标签',id:obj(tag),status:'active',parent:null})
                    }
                    const parent = new Task('父项')
                    parent.id = obj('parent')
                    const item = new Task('子项',parent)
                    item.id = obj('child')
                    item.tags = [flattenedTags[0],flattenedTags[1]]
                    item.note = '原始备注'
                    item.plannedDate = new Date(1800000000543)
                    parent.hasChildren = true
                    __setup__
                    const run = Function('flattenedTasks','flattenedProjects','flattenedTags','moveTasks','Task','inbox','Tag','Project','return ' + expression)
                    const reply = run(flattenedTasks, flattenedProjects, flattenedTags, moveTasks, Task, inbox, Tag, {Status:{Active:'active'}})
                    __inspect__
                    return reply
                }
            }
        }
        """#
    }

    // Use the real OS interpreter, including stdin and the outer JSON envelope.
    // Never resolve a macOS application or communicate with a real database.
    private func writer(setup: String = "", inspect: String = "") -> OmniTaskWriter {
        let source = Fixture.mock.replacingOccurrences(of: "__setup__", with: setup)
            .replacingOccurrences(of: "__inspect__", with: inspect) + "\n" +
            OmniTaskWriteScript.source.replacingOccurrences(of: "Application(", with: "FakeApp(")
        return OmniTaskWriter { data in
            guard !source.contains("Application(") else { throw TaskNotCreated("未允许真实读取") }
            return try OmniFocusScript.run(data, source: source)
        }
    }

    private func edit(_ changes: (inout OmniTaskValues) -> Void) -> OmniTaskChange {
        var after = Fixture.before
        changes(&after)
        return OmniTaskChange(id: "child", before: Fixture.before, after: after, note: nil)
    }

    private func direct(repeating: Bool = false, group: Bool = false, revision: Int64? = nil) -> OmniTaskChange {
        let state = OmniCatalog.CompletionState(repeating: repeating, past: false, modified: nil)
        let leaf = OmniCatalog.CompletionState(repeating: false, past: false, modified: revision)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: group ? ["child", "leaf"] : ["child"],
                                  parents: group ? ["leaf": "child"] : [:],
                                  completionStates: group ? ["child": state, "leaf": leaf] : ["child": state])
        var change = edit { $0.completed = true }
        change.completion = OmniCompletionIntent(id: "child", catalog: catalog, state: state)
        return change
    }

    @Test("仅调整甘特图计划日，写入前重查上游修改、重复系列和新出现的子任务")
    func ganttMoveChecksTheLiveTaskBeforeAssignment() async throws {
        var change = edit { $0.planned = Fixture.next }
        change.reschedule = .init(repeating: false, past: false, modified: nil)
        var changedClock = edit { $0.planned = Fixture.next.addingTimeInterval(1) }
        changedClock.reschedule = change.reschedule
        #expect(throws: Problem.self) { try changedClock.validate() }
        let verify = #"""
        if (item.plannedDate.getTime() !== 1800086400000 || item.parent !== parent ||
            item.completed || item.dueDate !== null || item.note !== '原始备注') throw Error()
        """#
        #expect(try await writer(inspect: verify).write(change).id == "child")
        for mutation in ["item.modified = new Date()", "item.hasChildren = true",
                         "item.repetitionRule = {}", "parent.repetitionRule = {}", "parent.completed = true"] {
            let blocked = writer(setup: mutation, inspect: "if (item.plannedDate.getTime() !== 1800000000543) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await blocked.write(change) }
        }
    }

    @Test("重复父项可添加普通子项，禁止独立重复、直接完成、移动和历史实例")
    func ordinaryChildInheritsParentSeries() async throws {
        let setup = Fixture.rules + "\nconst original = parent.repetitionRule = {}"
        let verify = #"""
        const added = flattenedTasks[countBefore]
        if (added.parent !== parent || flattenedTasks.length !== countBefore + 1 ||
            added.repetitionRule != null || added.completed || parent.completed ||
            parent.repetitionRule !== original || item.parent !== parent) throw Error()
        """#
        let child = OmniTaskChange(id: nil, before: nil, after: Fixture.before, note: nil)
        #expect(try await writer(setup: setup, inspect: verify).write(child).id == "created")
        var done = child.after
        done.completed = true
        var repeated = child.after
        repeated.recurrence = Fixture.weekly
        let inspect = "if (flattenedTasks.length !== countBefore || item.parent !== parent || parent.completed) throw Error()"
        let blocked = writer(setup: setup, inspect: inspect)
        for change in [OmniTaskChange(id: nil, before: nil, after: done, note: nil),
                       OmniTaskChange(id: nil, before: nil, after: repeated, note: nil),
                       edit({ $0.parentID = nil })] {
            await #expect(throws: TaskNotCreated.self) { try await blocked.write(change) }
        }
        for invalid in ["parent.isPastOccurrence = true", "parent.dropDate = new Date()"] {
            let excluded = writer(setup: setup + "\n" + invalid, inspect: inspect)
            await #expect(throws: TaskNotCreated.self) { try await excluded.write(child) }
        }
    }

    @Test func sopRejectsRenamedOrMovedTagBeforeInsertingAnyTask() async throws {
        let setup = #"""
        const destination = flattenedProjects[0], countBefore = flattenedTasks.length
        destination.status = 'active'
        destination.parentFolder = null
        Tag.Status.Active = 'active'
        const group = flattenedTags[0], label = flattenedTags[1]
        group.name = '实施'
        label.name = '复核'
        label.parent = group
        """#
        let group = PlanFacet(id: "a", path: ["实施"])
        let label = PlanFacet(id: "b", path: ["实施", "复核"])
        var catalog = ActionFixture.catalog([])
        catalog.tags = [group, label]
        catalog.tagMeta = Dictionary(uniqueKeysWithValues: [group, label].map {
            ($0.id, .init(status: .active, allowsNextAction: true))
        })
        catalog.mutuallyExclusiveTagIDs = []
        catalog.droppedTagIDs = []
        let source = try SOPOutline("- 新步骤 @tags(实施 › 复核)")
        let node = try #require(source.nodes.first)
        let properties = try SOPTaskAttributes(node, catalog: catalog, zone: .gmt)
        var values = OmniTaskValues(title: node.title, projectID: "p1", parentID: nil,
                                    tagIDs: [], planned: nil, due: nil, completed: false)
        properties.apply(to: &values)
        var change = OmniTaskChange(id: nil, before: nil, after: values, note: nil)
        change.sop = .init(project: "p1", name: "同名项目", folders: [], ancestors: [], attributes: properties)
        #expect(properties.selectedTags == [label])
        var moved = catalog
        moved.tags = [PlanFacet(id: "a", path: ["其他"]), PlanFacet(id: "b", path: ["其他", "复核"])]
        let short = try #require(SOPOutline("- 新步骤 @tags(复核)").nodes.first)
        let changed = try SOPTaskAttributes(short, catalog: moved, zone: .gmt)
        #expect(properties.tagIDs == changed.tagIDs)
        #expect(try SOPLineage.hash(properties) != SOPLineage.hash(changed))
        let good = writer(setup: setup, inspect: "if (flattenedTasks[countBefore].tags[0] !== label) throw Error()")
        #expect(try await good.write(change).id == "created")
        for edit in ["group.name = '归档'", "label.name = '其他'", "label.parent = null",
                     "group.status = 'onHold'", "label.status = 'dropped'"] {
            let stopped = writer(setup: setup + "\n" + edit,
                                 inspect: "if (flattenedTasks.length !== countBefore) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await stopped.write(change) }
        }
    }

    @Test func sopRechecksProjectAndCompleteAncestryBeforeInsertion() async throws {
        let setup = #"""
        const destination = flattenedProjects[0], countBefore = flattenedTasks.length
        destination.status = 'active'
        destination.parentFolder = {id:obj('folder'),parent:null}
        moveTasks([parent], destination)
        """#
        let fields = OmniTaskValues(title: "新步骤", projectID: "p1", parentID: "parent",
                                    tagIDs: [], planned: nil, due: nil, completed: false)
        var change = OmniTaskChange(id: nil, before: nil, after: fields, note: nil)
        let parent = try #require(SOPOutline("- 父项").nodes.first)
        let reviewed = try SOPTaskAttributes(parent, catalog: ActionFixture.catalog([]), zone: .gmt)
        change.sop = .init(project: "p1", name: "同名项目", folders: ["folder"],
                           ancestors: [.init(id: "parent", title: "父项", fields: reviewed)])
        let source = try SOPOutline("- 新步骤 @estimate(30m) @flagged @due(2028-05-01)")
        let attributes = try SOPTaskAttributes(source.nodes[0], catalog: ActionFixture.catalog([]), zone: .gmt)
        var expanded = fields
        attributes.apply(to: &expanded)
        var aware = OmniTaskChange(id: nil, before: nil, after: expanded, note: nil, sop: change.sop)
        #expect(throws: (any Error).self) { try aware.validate() }
        aware.sop?.attributes = attributes
        let writeFields = writer(setup: setup, inspect: """
            const created = flattenedTasks[countBefore]
            if (created.parent !== parent || created.name !== "新步骤" || created.estimatedMinutes !== 30 ||
                created.flagged !== true || !(created.dueDate instanceof Date)) throw Error()
            """)
        #expect(try await writeFields.write(aware).id == "created")
        var mismatched = change
        mismatched.sop?.attributes = attributes
        #expect(throws: (any Error).self) { try mismatched.validate() }
        let success = writer(setup: setup, inspect: "if(flattenedTasks[countBefore].parent !== parent) throw Error()")
        #expect(try await success.write(change).id == "created")
        for invalid in ["destination.status = 'onHold'", "destination.name = '改名'",
                        "destination.parentFolder = null", "destination.repetitionRule = {}",
                        "parent.name = '其他'", "parent.repetitionRule = {}", "parent.completed = true",
                        "parent.deferDate = new Date()", "parent.estimatedMinutes = 45", "parent.flagged = true",
                        "parent.tags = [flattenedTags[0]]", "parent.plannedDate = new Date()",
                        "moveTasks([parent], flattenedProjects[1])", "parent.parent = item"] {
            let blocked = writer(setup: setup + "\n" + invalid,
                                 inspect: "if(flattenedTasks.length !== countBefore) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await blocked.write(change) }
        }
        var invalid = change
        invalid.sop = .init(project: "p1", name: "同名项目", folders: [], ancestors: [])
        #expect(throws: (any Error).self) { try invalid.validate() }
        let withNote = OmniTaskChange(id: nil, before: nil, after: fields, note: "勿发送", sop: change.sop)
        #expect(throws: (any Error).self) { try withNote.validate() }
    }

    @Test func createsNativeRuleAndRefusesUnsupportedConstructorBeforeTaskCreation() async throws {
        var fields = Fixture.before
        fields.recurrence = Fixture.weekly
        let change = OmniTaskChange(id: nil, before: nil, after: fields, note: Fixture.note)
        let verify = #"""
        const added = flattenedTasks[countBefore], rule = added.repetitionRule
        if (!rule || added.parent !== parent || flattenedTasks.length !== countBefore + 1 ||
            rule.scheduleType !== S.Regularly || rule.anchorDateKey !== A.PlannedDate ||
            rule.ruleString !== 'FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR' ||
            !rule.catchUpAutomatically || !added.plannedDate || added.completed) throw Error()
        """#
        #expect(try await writer(setup: Fixture.rules, inspect: verify).write(change).id == "created")
        for scenario in ["Task.RepetitionRule = undefined", "Task.RepetitionScheduleType = null",
                         "Task.RepetitionRule = function(){throw Error()}", "parent.repetitionRule = {}"] {
            let rejected = writer(setup: Fixture.rules + "\n" + scenario,
                                  inspect: "if(flattenedTasks.length !== countBefore) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await rejected.write(change) }
        }
    }

    @Test func comparesNormalizedOriginalAndUpdatesOrClearsOnlyRequestedRule() async throws {
        let existing = Fixture.rules + "\n" + #"""
        item.repetitionRule = new Task.RepetitionRule('BYDAY=FR,MO;INTERVAL=2;FREQ=WEEKLY',null,S.Regularly,A.PlannedDate,true)
        """#
        var original = Fixture.before
        original.recurrence = Fixture.weekly
        var updated = original
        updated.recurrence = Fixture.relative
        updated.due = Fixture.next
        let change = OmniTaskChange(id:"child", before:original, after:updated, note:nil)
        let check = #"""
        const rule=item.repetitionRule
        if (rule.ruleString!=='FREQ=DAILY;INTERVAL=3' || rule.scheduleType!==S.FromCompletion ||
            rule.anchorDateKey!==A.DueDate || rule.catchUpAutomatically || !item.dueDate ||
            item.plannedDate.getTime()!==1800000000543 || item.parent!==parent || item.completed) throw Error()
        """#
        #expect(try await writer(setup: existing, inspect: check).write(change).id == "child")
        let clear = OmniTaskChange(id:"child", before:original, after:Fixture.before, note:nil)
        let verify = "if(item.repetitionRule!==null || !item.plannedDate || item.parent!==parent) throw Error()"
        #expect(try await writer(setup: existing, inspect: verify).write(clear).id == "child")
        for mutation in ["item.repetitionRule=null","item.repetitionRule.catchUpAutomatically=false",
                         "item.repetitionRule.ruleString+=';COUNT=3'","item.repetitionRule.anchorDateKey=A.DueDate"] {
            let rejected = writer(setup: existing + "\n" + mutation, inspect: "if(item.dueDate) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await rejected.write(change) }
        }
    }

    @Test func nestedRuleAddedRemotelyStopsParentChangeBeforeMutation() async throws {
        let setup = Fixture.rules + "\n" + #"""
        const sub = new Task("下级",item), leaf = new Task("孙项",sub)
        sub.id = obj("sub")
        leaf.id = obj("leaf")
        item.hasChildren = sub.hasChildren = true
        item.children = [sub]
        sub.children = [leaf]
        """#
        let change = edit { $0.recurrence = Fixture.weekly; $0.title = Fixture.title }
        #expect(try await writer(setup: setup).write(change).id == "child")
        let blocked = writer(setup: setup + "\nleaf.repetitionRule = {}",
                             inspect: "if (item.repetitionRule || item.name !== '子项') throw Error()")
        await #expect(throws: TaskNotCreated.self) { try await blocked.write(change) }
    }

    @Test func unknownSeriesSurvivesUnrelatedEditAndCannotBeOverwrittenByStaleDraft() async throws {
        let setup = Fixture.rules + "\n" + #"""
        const original = item.repetitionRule = {ruleString:'FREQ=DAILY;COUNT=7'}
        """#
        let verify = "if (item.repetitionRule !== original) throw Error()"
        let preserved = writer(setup: setup, inspect: verify)
        #expect(try await preserved.write(edit { $0.title = Fixture.title }).id == "child")
        await #expect(throws: TaskNotCreated.self) {
            try await preserved.write(edit { $0.recurrence = Fixture.weekly })
        }
    }

    @Test func nativeGroupTogglesOnlyParentAndRejectsNewHiddenChild() async throws {
        let setup = #"""
        const leaf = new Task('已有的下级',item)
        leaf.id = obj('leaf')
        item.hasChildren = true
        item.children = [leaf]
        let calls = 0
        item.markComplete = () => { calls++; item.completed=true; return item }
        leaf.markComplete = () => { throw Error() }
        """#
        let success = "if(calls !== 1 || !item.completed || leaf.completed) throw Error()"
        let change = direct(group: true)
        #expect(try await writer(setup: setup, inspect: success).write(change).id == "child")
        for mutation in ["item.children.push(new Task('新任务',item))", "leaf.id=obj('other')",
                         "item.children=[]", "item.hasChildren=false", "item.modified = new Date()",
                         "leaf.name='已变更'; leaf.dueDate=new Date(); leaf.modified=new Date()"] {
            let test = writer(setup: setup + "\n" + mutation, inspect: "if(calls) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await test.write(change) }
        }
        let original: Int64 = 1_800_000_000_123
        let versioned = direct(group: true, revision: original)
        let baseline = setup + "\nleaf.modified = new Date(\(original))"
        #expect(try await writer(setup: baseline, inspect: success).write(versioned).id == "child")
        for mutation in ["leaf.modified = null", "leaf.modified = new Date(\(original + 1))"] {
            let changed = writer(setup: baseline + "\n" + mutation, inspect: "if(calls) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await changed.write(versioned) }
        }
    }

    @Test func nativeRepeatReturnsOneHistoryIDAndBlocksUnexpectedSeriesChanges() async throws {
        let setup = #"""
        item.repetitionRule = {}
        let calls = 0
        item.markComplete = () => {
            calls++
            const copy = Object.assign({},item,{id:obj('child.0'),completed:true})
            flattenedTasks.push(copy)
            item.plannedDate = new Date(1800086400000)
            return copy
        }
        """#
        let test = writer(setup: setup, inspect: "if(calls !== 1 || item.completed) throw Error()")
        let change = direct(repeating: true)
        #expect(try await test.write(change).id == "child.0")
        for mutation in ["item.repetitionRule=null", "item.isPastOccurrence=true",
                         "item.modified = new Date()", "parent.completed=true",
                         "flattenedTasks.push({id:obj('child.0')})"] {
            let rejected = writer(setup: setup + "\n" + mutation, inspect: "if(calls) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await rejected.write(change) }
        }
        await #expect(throws: TaskNotCreated.self) {
            try await writer(setup: setup, inspect: "if(calls) throw Error()").write(direct())
        }
    }

    @Test func directStatusRejectsExtraChangesAndMismatchedHistoryReceipts() async throws {
        let change = direct(repeating: true)
        var after = change.after
        after.title = Fixture.title
        let mixed = OmniTaskChange(id: change.id, before: change.before, after: after, note: nil,
                                   completion: change.completion)
        #expect(throws: Problem.self) { try mixed.validate() }
        for id in ["other.0", "child.1.2", "child.bad", "child", "child.0/1"] {
            let reply = try JSONEncoder().encode(["id": "child", "occurrenceID": id])
            let transport = OmniTaskWriter { _ in reply }
            await #expect(throws: Problem.self) { try await transport.write(change) }
        }
        let reply = try JSONEncoder().encode(["id": "child", "occurrenceID": "child.0"])
        let transport = OmniTaskWriter { _ in reply }
        await #expect(throws: Problem.self) { try await transport.write(direct()) }
    }

    @Test func createInsideInboxParentAndUseExactProjectAndTagIDs() async throws {
        var after = Fixture.before
        after.title = Fixture.title
        after.tagIDs = ["b"]
        after.due = Fixture.next
        let verify = #"""
        const t = flattenedTasks[flattenedTasks.length - 1]
        if (t.parent !== parent || t.tags.length !== 1 || t.tags[0] !== flattenedTags[1] ||
            t.note.indexOf('paperisle://task/quote') < 0 || !t.note.includes('\n') ||
            t.plannedDate.getTime() !== 1800000000000 || t.dueDate.getTime() !== 1800086400000) throw Error()
        """#
        let child = OmniTaskChange(id: nil, before: nil, after: after, note: Fixture.note)
        #expect(try await writer(inspect: verify).write(child).id == "created")
        after.parentID = nil
        after.projectID = "p2"
        let project = OmniTaskChange(id: nil, before: nil, after: after, note: nil)
        let exact = "if (flattenedTasks.pop().containingProject !== flattenedProjects[1]) throw Error()"
        #expect(try await writer(inspect: exact).write(project).id == "created")
    }

    @Test func editMovesOnlySelectedTaskAndPreservesUnchangedFields() async throws {
        let change = edit {
            $0.title = Fixture.title
            $0.parentID = nil
            $0.projectID = "p1"
            $0.tagIDs = ["a", "c"]
            $0.completed = true
            $0.due = Fixture.next
        }
        let inspect = #"""
        if (item.containingProject !== flattenedProjects[0] || item.note !== '原始备注' ||
            item.tags[0] !== flattenedTags[0] || item.tags[1] !== flattenedTags[2] ||
            item.plannedDate.getTime() !== 1800000000543 || item.dueDate.getTime() !== 1800086400000 ||
            !item.completed || parent.completed || parent.name !== '父项') throw Error()
        """#
        #expect(try await writer(inspect: inspect).write(change).id == "child")
    }

    @Test func estimatesAndFlagsCanBeSetClearedOrPreserved() async throws {
        let setting = edit {
            $0.estimatedMinutes = 35
            $0.flagged = true
        }
        let after = "if (item.estimatedMinutes !== 35 || item.flagged !== true) throw Error()"
        #expect(try await writer(inspect: after).write(setting).id == "child")
        let setup = "item.estimatedMinutes = 35; item.flagged = true"
        let rename = edit { $0.title = Fixture.title }
        #expect(try await writer(setup: setup, inspect: after).write(rename).id == "child")
        var cleared = Fixture.before
        cleared.flagged = false
        let clearing = OmniTaskChange(id: setting.id, before: setting.after, after: cleared, note: nil)
        let empty = "if (item.estimatedMinutes !== null || item.flagged !== false) throw Error()"
        #expect(try await writer(setup: setup, inspect: empty).write(clearing).id == "child")
        await #expect(throws: TaskNotCreated.self) {
            try await writer(setup: "item.estimatedMinutes = 10; item.flagged = true").write(clearing)
        }
    }

    @Test func reopenClearDatesAndMoveToInbox() async throws {
        var before = Fixture.before
        before.completed = true
        before.due = Fixture.next
        var after = before
        after.completed = false
        after.parentID = nil
        after.due = nil
        after.planned = nil
        after.tagIDs = []
        let change = OmniTaskChange(id: "child", before: before, after: after, note: nil)
        let setup = "item.completed = true; item.dueDate = new Date(1800086400000)"
        let inspect = #"""
        if (item.parent !== null || item.containingProject !== null || item.plannedDate !== null ||
            item.dueDate !== null || item.tags.length || item.completed) throw Error()
        """#
        #expect(try await writer(setup: setup, inspect: inspect).write(change).id == "child")
    }

    @Test func routineRechecksRevisionAndAncestorsBeforeWriting() async throws {
        var change = edit { $0.title = "已分拣" }
        change.expectedModified = OmniActionFixture.revision
        let initial = "item.modified = new Date(\(OmniActionFixture.revision));"
        #expect(try await writer(setup: initial).write(change).id == "child")
        for mutation in ["item.modified = new Date(0)", "item.hasChildren = true",
                         "parent.repetitionRule = {}", "item.repetitionRule = {}"] {
            let safe = writer(setup: initial + mutation, inspect: "if(item.name !== '子项') throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await safe.write(change) }
        }
    }

    @Test func staleAndUnsafeUpdatesStopBeforeMutation() async throws {
        let change = edit { $0.title = "即将提交"; $0.completed = true }
        for scenario in [
            "item.name = '子项 '", "item.completed = true", "item.dropDate = new Date()",
            "item.dueDate = new Date()", "item.plannedDate = new Date(1800000001543)",
            "item.tags = []", "item.parent = null", "item.containingProject = flattenedProjects[0]",
            "item.repetitionRule = {}", "item.hasChildren = true", "parent.repetitionRule = {}",
            "parent.completed = true", "parent.parent = item", "flattenedTasks.pop()"
        ] {
            let safe = writer(setup: scenario, inspect: "if(item.name === '即将提交') throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await safe.write(change) }
        }
    }

    @Test func targetMustExistAndAcceptTheAssignment() async throws {
        let change = edit { $0.parentID = nil; $0.projectID = "p1"; $0.tagIDs = ["a", "c"] }
        let cases = [
            "flattenedProjects.shift()", "flattenedProjects[0].dropDate = new Date()",
            "flattenedProjects[0].completed = true", "flattenedTags.pop()",
            "flattenedTags[2].status = Tag.Status.Dropped",
            "flattenedTags[0].parent = flattenedTags[2].parent = {childrenAreMutuallyExclusive:true,parent:null,id:obj('q')}"
        ]
        for invalid in cases {
            let safe = writer(setup: invalid, inspect: "if (item.parent !== parent) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await safe.write(change) }
        }
        let mismatch = edit { $0.projectID = "p1" }
        await #expect(throws: TaskNotCreated.self) { try await writer().write(mismatch) }
    }

    @Test func untrustedInputAndMissingReceiptsNeverTriggerAnotherWrite() async throws {
        let blocked = OmniTaskWriter { _ in
            Issue.record("无效请求不应执行写入")
            return Data()
        }
        let invalid = [edit { $0.tagIDs = ["a", "a"] }, edit { $0.parentID = "child" },
                       edit { $0.due = .distantFuture }, edit { $0.title = "" }, edit { $0.projectID = "bad/id" },
                       OmniTaskChange(id: nil, before: Fixture.before, after: Fixture.before, note: nil),
                       OmniTaskChange(id: "child", before: nil, after: Fixture.before, note: nil),
                       OmniTaskChange(id: "child", before: Fixture.before, after: Fixture.before, note: Fixture.note)]
        for change in invalid {
            await #expect(throws: TaskNotCreated.self) { try await blocked.write(change) }
        }
        let change = edit { $0.title = Fixture.title }
        for malformed in [#"{"id":"wrong"}"#, #"{"id":"child","failure":"stale"}"#,
                          #"{"failure":"unknown"}"#, "[]", ""] {
            let target = OmniTaskWriter { _ in Data(malformed.utf8) }
            await #expect(throws: Problem.self) { try await target.write(change) }
        }
        let partial = writer(setup: "Object.defineProperty(item, 'name', {value:'子项', writable:false})")
        await #expect(throws: Problem.self) { try await partial.write(change) }
    }
}

extension OmniTaskWriterTests {
    @Test func executionRouteAndInheritedCompletion() async throws {
        var before = Fixture.before
        before.completed = true
        let reopen = OmniTaskChange(id: "child", before: before, after: Fixture.before, note: nil,
                                    expectedModified: OmniActionFixture.revision,
                                    execution: .init(source: nil, destination: nil))
        let setup = "item.modified=new Date(\(OmniActionFixture.revision));item.completed=true;"
        await #expect(throws: TaskNotCreated.self) { try await writer(setup: setup).write(reopen) }
        #expect(try await writer(setup: setup + "item.completionDate=new Date()").write(reopen).id == "child")
        var move = edit { $0.projectID = "p1"; $0.parentID = nil }
        move.expectedModified = OmniActionFixture.revision
        move.execution = .init(source: nil, destination: .init(id: "p1", name: "同名项目", folders: []))
        let initial = "item.modified=new Date(\(OmniActionFixture.revision));Object.assign(flattenedProjects[0],{status:'active',repetitionRule:null,parentFolder:null});"
        #expect(try await writer(setup: initial).write(move).id == "child")
        let conflict = writer(setup: initial + "flattenedProjects[0].parentFolder={id:obj('other')}",
                              inspect: "if(item.parent!==parent)throw Error()")
        await #expect(throws: TaskNotCreated.self) { try await conflict.write(move) }
    }
}

extension OmniTaskWriterTests {
    @Test(arguments: [true, false])
    func guardedReviewCreation(waiting: Bool) async throws {
        let target = OmniTarget(id: "child", modified: OmniActionFixture.revision, project: nil, parent: "parent", group: false)
        let guardSource = ReviewCreation(target: target, waitingTag: waiting ? "a" : nil)
        let values = OmniTaskValues(title: "新行动", projectID: nil, parentID: waiting ? "parent" : "child",
                                    tagIDs: [], planned: nil, due: nil, completed: false)
        let change = OmniTaskChange(id: nil, before: nil, after: values, note: nil,
                                    execution: .init(source: nil, destination: nil), reviewCreation: guardSource)
        var moved = values
        moved.parentID = nil
        #expect(throws: Problem.self) { try guardSource.validate(moved) }
        let setup = """
        item.modified=new Date(\(target.modified))
        Tag.Status.OnHold='hold'
        flattenedTags[0].status='hold'
        const originalCount=flattenedTasks.length
        """
        #expect(try await writer(setup: setup).write(change).id == "created")
        let failures = ["item.modified=new Date(1)", "item.completed=true", "item.parent=null",
                        "item.hasChildren=true","parent.repetitionRule={}"] +
            (waiting ? ["item.tags=[]", "flattenedTags[0].status='active'"] : [])
        for instruction in failures {
            let mock = writer(setup: setup + "\n" + instruction,
                              inspect: "if(flattenedTasks.length!==originalCount) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await mock.write(change) }
        }
    }
}
