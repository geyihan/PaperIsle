import Foundation

/// The outer interpreter receives a fixed program only. The inner Omni Automation
/// interpreter receives the request as one quoted JSON string, never as code.
/// See https://omni-automation.com/omnifocus/task.html and /database.html.
enum OmniTaskWriteScript {
    /// The typed Swift model produces the only allowed inputs. OmniFocus may
    /// change component order or include the default interval on read-back.
    private static let repetition = #"""
    const regular = '\#(OmniRepeatRule.Schedule.regular.rawValue)'
    const afterCompletion = '\#(OmniRepeatRule.Schedule.afterCompletion.rawValue)'
    const planned = '\#(OmniRepeatRule.Anchor.planned.rawValue)'
    const due = '\#(OmniRepeatRule.Anchor.due.rawValue)'
    const defaultInterval = 'INTERVAL=\#(OmniRepeatRule.intervals.lowerBound)'
    const byDay = 'BYDAY='
    function normalized(raw) {
        if (typeof raw !== 'string' || !raw.length || raw.length > \#(OmniRepeatRule.maxRuleLength)) return null
        const keys = new Set(), parts = []
        for (const pair of raw.split(';')) {
            const field = pair.split('=')[0]
            if (!field || keys.has(field)) return null
            keys.add(field)
            if (pair === defaultInterval) continue
            parts.push(pair.startsWith(byDay) ? byDay + pair.slice(byDay.length).split(',').sort().join(',') : pair)
        }
        return parts.sort().join(';')
    }
    function nativeOptions(rule) {
        const types = Task.RepetitionScheduleType, anchors = Task.AnchorDateKey
        if (!types || !anchors || typeof rule.catchUp !== 'boolean') throw Error()
        const schedule = rule.schedule === regular ? types.Regularly :
            rule.schedule === afterCompletion ? types.FromCompletion : null
        const anchor = rule.anchor === planned ? anchors.PlannedDate : rule.anchor === due ? anchors.DueDate : null
        if (schedule == null || anchor == null || !normalized(rule.ruleString)) throw Error()
        return {schedule, anchor}
    }
    function sameRule(remote, expected) {
        if (!remote || !expected) return remote == null && expected == null
        const options = nativeOptions(expected)
        return remote.scheduleType === options.schedule && remote.anchorDateKey === options.anchor &&
            remote.catchUpAutomatically === expected.catchUp &&
            normalized(remote.ruleString) === normalized(expected.ruleString)
    }
    function makeRule(rule, values) {
        if (rule == null) return null
        const options = nativeOptions(rule)
        if ((rule.anchor === planned ? values.planned : values.due) == null) throw Error()
        const result = new Task.RepetitionRule(rule.ruleString, null, options.schedule, options.anchor, rule.catchUp)
        if (!sameRule(result, rule)) throw Error()
        return result
    }
    """#

    static let expression = #"""
    function edit(request) {
        const fail = failure => JSON.stringify({failure})
        const id = value => value == null ? null : value.id.primaryKey
        const key = value => value == null ? null : value
        const maxDepth = \#(PlanPolicy.maxDepth)
        const second = value => value == null ? null : Math.floor(value / 1000)
        const date = value => value == null ? null : new Date(value)
        const past = task => task.isPastOccurrence === true || /[.][0-9]+$/.test(id(task))
        const sameTime = (remote, local) => second(remote == null ? null : remote.getTime()) === second(local)
        \#(repetition)
        const sameTags = (tags, ids) => {
            if (tags.length !== ids.length) return false
            const current = new Set(tags.map(id))
            return current.size === ids.length && ids.every(tag => current.has(tag))
        }
        function same(task, record) {
            const parent = task.parent
            const parentID = parent !== null && parent.project === null ? id(parent) : null
            const sameEst = !estChange || (task.estimatedMinutes == null || task.estimatedMinutes === 0 ?
                null : Math.round(task.estimatedMinutes)) === key(record.estimatedMinutes)
            const sameFlag = !flagChange || (task.flagged === true) === (record.flagged === true)
            return task.name === record.title && task.completed === record.completed &&
                id(task.containingProject) === key(record.projectID) && parentID === key(record.parentID) &&
                sameTime(task.plannedDate, record.planned) && sameTime(task.dueDate, record.due) &&
                sameTags(task.tags, record.tagIDs) && sameEst && sameFlag
        }
        function usable(tag, fields) {
            let current = tag, depth = 0
            const expected = fields == null ? null : fields.selectedTags.find(row => row.id === id(tag))
            if (request.sop != null && (!expected || !Array.isArray(expected.path))) return false
            while (current !== null) {
                if (++depth > maxDepth || current.status === Tag.Status.Dropped) return false
                if (expected && (Tag.Status.Active == null || current.status !== Tag.Status.Active ||
                    current.name.trim() !== expected.path[expected.path.length - depth])) return false
                current = current.parent
            }
            return !expected || expected.path.length === depth
        }
        function sameAncestor(task, fields) {
            if (fields == null) return true
            const estimate = task.estimatedMinutes == null || task.estimatedMinutes === 0 ?
                null : Math.round(task.estimatedMinutes)
            return task.deferDate == null && sameTime(task.plannedDate, fields.planned) &&
                sameTime(task.dueDate, fields.due) && estimate === key(fields.estimatedMinutes) &&
                (task.flagged === true) === (fields.flagged === true) &&
                sameTags(task.tags, fields.tagIDs) && task.tags.every(tag => usable(tag, fields))
        }
        function checkParent(current, excluded, changesStatus) {
            let depth = 1
            while (current !== null) {
                if (past(current) || (changesStatus && current.repetitionRule != null)) return 'repeating'
                if (current.completed || current.dropDate !== null || id(current) === excluded) return 'parent'
                if (current.project !== null) return null
                if (++depth > maxDepth) return 'parent'
                current = current.parent
            }
            return null
        }

        // Compare the entire group, even when the current view is filtered.
        // Never issue separate mutations for children. The source owns how a
        // group's completion affects its descendants and existing history.
        function checkDescendants(root, accept) {
            const stack = [root], seen = new Set([id(root)])
            while (stack.length) {
                const parent = stack.pop()
                if (!parent.hasChildren) continue
                const children = parent.children
                if (!children || !children.length) return false
                for (const child of children) {
                    if (seen.size >= \#(PlanPolicy.maxRemote) || seen.has(id(child)) || !accept(child, parent)) return false
                    seen.add(id(child))
                    stack.push(child)
                }
            }
            return true
        }
        function sameGroup(root, edges, revisions) {
            const expected = new Map(Object.entries(edges))
            const modified = new Map(Object.entries(revisions))
            return checkDescendants(root, (child, parent) => {
                const childID = id(child), revision = child.modified
                return expected.get(childID) === id(parent) &&
                    (revision == null ? null : revision.getTime()) === key(modified.get(childID)) &&
                    expected.delete(childID)
            }) && expected.size === 0
        }

        let estChange = false, flagChange = false
        let started = false
        try {
            const before = request.before, after = request.after
            const creating = request.id == null
            const direct = request.completion
            const reschedule = request.reschedule
            const oldRule = creating ? null : before.recurrence
            const newRule = after.recurrence
            const ruleChange = oldRule && newRule ?
                oldRule.ruleString !== newRule.ruleString || oldRule.schedule !== newRule.schedule ||
                oldRule.anchor !== newRule.anchor || oldRule.catchUp !== newRule.catchUp :
                (oldRule != null) !== (newRule != null)
            if (ruleChange && (direct || after.completed || (!creating && before.completed))) return fail('invalid')
            let preparedRule
            if (ruleChange) {
                try { preparedRule = makeRule(newRule, after) }
                catch (_) { return fail('recurrence') }
            }
            // An ordinary new child can inherit a repeating parent's cycle.
            // Moving an existing task, nesting a rule or closing a child here cannot.
            const moving = !creating && (before.projectID !== after.projectID || before.parentID !== after.parentID)
            const statusChange = creating ? after.completed : before.completed !== after.completed
            const planChange = creating ? after.planned != null : second(before.planned) !== second(after.planned)
            const dueChange = creating ? after.due != null : second(before.due) !== second(after.due)
            estChange = key(creating ? null : before.estimatedMinutes) !== key(after.estimatedMinutes)
            flagChange = after.flagged != null && (creating || before.flagged !== after.flagged)
            const actions = flattenedTasks
            const findAction = identity => {
                if (typeof Task !== 'undefined' && typeof Task.byIdentifier === 'function') {
                    const hit = Task.byIdentifier(identity)
                    return hit && hit.project === null ? hit : null
                }
                return actions.find(t => t.project === null && id(t) === identity)
            }
            const findProject = identity => {
                if (typeof Project !== 'undefined' && typeof Project.byIdentifier === 'function') {
                    return Project.byIdentifier(identity)
                }
                return flattenedProjects.find(p => id(p) === identity)
            }
            const rescheduleMode = request.rescheduleMode || 'planOnly'
            if (direct && (creating || !statusChange || moving || planChange || dueChange || estChange || flagChange ||
                           before.title !== after.title || request.note != null)) return fail('invalid')
            if (reschedule) {
                const modeValid =
                    (rescheduleMode === 'planOnly' && planChange && !dueChange && before.planned != null && after.planned != null) ||
                    (rescheduleMode === 'dueOnly' && !planChange && dueChange && before.due != null && after.due != null) ||
                    (rescheduleMode === 'shiftBoth' && planChange && dueChange && before.planned != null && after.planned != null &&
                     before.due != null && after.due != null && after.planned <= after.due)
                if (creating || direct || !modeValid || moving || ruleChange || estChange || flagChange ||
                    statusChange || after.completed || before.title !== after.title || request.note != null) {
                    return fail('invalid')
                }
            }
            let task = creating ? null : findAction(request.id)
            if (!creating) {
                if (!task || task.dropDate !== null || task.effectiveDropDate != null || !same(task, before)) {
                    return fail('stale')
                }
                if (past(task)) return fail('repeating')
                if (request.expectedModified != null &&
                    (task.hasChildren || task.repetitionRule != null || task.modified == null ||
                     task.modified.getTime() !== request.expectedModified ||
                     checkParent(task.parent, request.id, true))) return fail('stale')
                if ((oldRule || ruleChange) && !sameRule(task.repetitionRule, oldRule)) return fail('stale')
                if (reschedule && (task.hasChildren || task.repetitionRule != null || !sameTags(task.tags, after.tagIDs) ||
                    (task.modified == null ? null : task.modified.getTime()) !== reschedule.modified)) return fail('stale')
                if (direct) {
                    const state = direct.state
                    const modified = task.modified
                    const repeating = task.repetitionRule != null
                    if (state.past || state.repeating !== repeating || !sameTags(task.tags, after.tagIDs) ||
                        (modified == null ? null : modified.getTime()) !== state.modified ||
                        !sameGroup(task, direct.descendants, direct.revisions)) return fail('stale')
                    if (repeating) {
                        if (!after.completed) return fail('repeating')
                        const prefix = request.id + '.'
                        const previous = actions.filter(t => id(t).startsWith(prefix))
                        if (previous.length !== direct.priorOccurrences) return fail('stale')
                    }
                }
                if (!direct && (moving || statusChange) && task.hasChildren) return fail('group')
                if (!direct && (moving || statusChange) && task.repetitionRule != null) {
                    return fail('repeating')
                }
                // A top-level task may have no parent task to walk. Check
                // the actual source project as well as the destination.
                if (moving) {
                    const source = task.containingProject
                    if (source && source.repetitionRule != null) return fail('repeating')
                    if (source && (source.completed || source.effectiveCompletionDate != null ||
                        source.dropDate != null || source.effectiveDropDate != null)) return fail('stale')
                    if (task.effectiveCompletionDate != null &&
                        (!task.completed || task.completionDate == null)) return fail('stale')
                }
                const origin = checkParent(task.parent, request.id, !direct && (statusChange || moving || reschedule))
                if (origin) return fail(origin)
            }
            \#(ExecutionRoute.script)
            const project = after.projectID == null ? null : findProject(after.projectID)
            if (after.projectID != null && (!project || project.completed || project.dropDate !== null ||
                                      project.effectiveDropDate != null ||
                                      (moving && project.effectiveCompletionDate != null))) return fail('project')
            if (request.execution != null) {
                if (!executionProject(task ? task.containingProject : null, request.execution.source) ||
                    !executionProject(project, request.execution.destination) ||
                    (task && (task.hasChildren !== false || task.repetitionRule !== null ||
                        (before.completed && task.completionDate == null) ||
                        (!before.completed && task.effectiveCompletionDate != null)))) return fail('stale')
            }
            if (request.reviewCreation != null) {
                function stillOpen(source) {
                    \#(OmniTarget.checks)
                    const current = lookup(source.target.id)
                    if (!resolve(current, source.target, true) || current.repetitionRule !== null) return false
                    if (source.waitingTag == null) return true
                    return Tag.Status.OnHold != null &&
                        current.tags.some(tag => key(tag) === source.waitingTag && tag.status === Tag.Status.OnHold)
                }
                if (!creating || !stillOpen(request.reviewCreation)) return fail('stale')
            }
            if (request.sop != null) {
                const scope = request.sop
                const accepted = scope.attributes
                if (after.completed || newRule != null || request.note != null) return fail('invalid')
                if (accepted == null) {
                    if (planChange || dueChange || estChange || flagChange || after.tagIDs.length) return fail('invalid')
                } else if (after.title !== accepted.title || key(after.planned) !== key(accepted.planned) ||
                           key(after.due) !== key(accepted.due) || key(after.estimatedMinutes) !== key(accepted.estimatedMinutes) ||
                           (after.flagged === true) !== (accepted.flagged === true) || !Array.isArray(accepted.tagIDs) ||
                           accepted.tagIDs.length !== after.tagIDs.length ||
                           new Set(accepted.tagIDs).size !== accepted.tagIDs.length ||
                           !accepted.tagIDs.every(value => after.tagIDs.includes(value))) return fail('invalid')
                if (!creating || !project || typeof Project === 'undefined' || !Project.Status ||
                    Project.Status.Active == null || project.status !== Project.Status.Active ||
                    id(project) !== scope.project || project.name.trim() !== scope.name ||
                    project.repetitionRule != null) return fail('project')
                let folder = project.parentFolder
                for (const expected of scope.folders) {
                    if (!folder || id(folder) !== expected) return fail('project')
                    folder = folder.parent
                }
                if (folder !== null) return fail('project')
                let parent = after.parentID == null ? null : findAction(after.parentID)
                for (const expected of scope.ancestors) {
                    if (!parent || parent.project !== null || id(parent) !== expected.id ||
                        id(parent.containingProject) !== scope.project || parent.name !== expected.title ||
                        parent.completed !== false || parent.dropDate !== null || parent.effectiveDropDate != null ||
                        past(parent) || parent.repetitionRule != null ||
                        !sameAncestor(parent, expected.fields)) return fail('parent')
                    parent = parent.parent
                }
                if (parent !== null && id(parent.project) !== scope.project) return fail('parent')
            }
            const enablingRule = ruleChange && newRule != null
            if (enablingRule && task && !checkDescendants(task, child =>
                past(child) || child.repetitionRule == null)) return fail('repeating')
            if (project && !direct && (moving || statusChange || enablingRule || reschedule) &&
                project.repetitionRule != null) return fail('repeating')
            let target = project
            if (after.parentID != null) {
                target = findAction(after.parentID)
                if (!target || id(target.containingProject) !== key(after.projectID)) return fail('parent')
                const invalid = checkParent(target, request.id, !direct && (statusChange || moving || enablingRule || request.execution != null))
                if (invalid) return fail(invalid)
            }
            if (planChange) {
                const sample = task || (target && target.task ? target.task : target) || actions[0]
                if (sample && sample.plannedDate === undefined) return fail('planned')
            }
            const desired = new Set(after.tagIDs)
            const changeTags = creating || !sameTags(task.tags, after.tagIDs)
            const tags = []
            if (changeTags && desired.size) {
                const exclusive = new Set()
                for (const tag of flattenedTags) {
                    if (!desired.has(id(tag))) continue
                    if (!usable(tag, request.sop == null ? null : request.sop.attributes)) return fail('tag')
                    const container = tag.parent
                    if (container && container.childrenAreMutuallyExclusive) {
                        const group = id(container)
                        if (exclusive.has(group)) return fail('tag')
                        exclusive.add(group)
                    }
                    tags.push(tag)
                }
                if (tags.length !== desired.size) return fail('tag')
            }

            // All identity, conflict and field checks precede the first mutation.
            // An exception after this point requires a fresh read, not a retry.
            started = true
            if (creating) {
                task = target ? new Task(after.title, target) : new Task(after.title)
                if (request.note != null) task.note = request.note
            } else {
                if (moving) moveTasks([task], target || inbox.ending)
                if (before.title !== after.title) task.name = after.title
            }
            if (planChange) task.plannedDate = date(after.planned)
            if (dueChange) task.dueDate = date(after.due)
            if (estChange) task.estimatedMinutes = key(after.estimatedMinutes)
            if (flagChange) task.flagged = after.flagged
            if (ruleChange) task.repetitionRule = preparedRule
            if (changeTags) {
                const old = task.tags
                const existing = new Set(old.map(id))
                const remove = old.filter(tag => !desired.has(id(tag)))
                const add = tags.filter(tag => !existing.has(id(tag)))
                if (remove.length) task.removeTags(remove)
                if (add.length) task.addTags(add)
            }
            if (statusChange) {
                if (after.completed) {
                    const finished = task.markComplete()
                    if (direct && direct.state.repeating && finished && id(finished) !== request.id) {
                        if (!same(finished, after) || !past(finished)) return fail('partial')
                        return JSON.stringify({id: request.id, occurrenceID: id(finished)})
                    }
                } else task.markIncomplete()
            }
            if ((ruleChange || newRule) && !sameRule(task.repetitionRule, newRule)) return fail('partial')
            if (!same(task, after) || (request.note != null && task.note !== request.note)) return fail('partial')
            return JSON.stringify({id: id(task)})
        } catch (error) {
            return fail(started ? 'partial' : 'invalid')
        }
    }
    """#

    static let source = program(expression)

    // Only static programs are passed here. User input stays on standard input.
    static func program(_ expression: String) -> String {
        #"""
    ObjC.import('Foundation')
    function run() {
        let sent = false
        try {
            const data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
            const raw = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding))
            const input = JSON.stringify(raw).replace(/\u2028/g, '\\u2028').replace(/\u2029/g, '\\u2029')
            const app = Application('\#(OmniFocusScript.bundleID)')
            if (!app.defaultDocument.id()) return JSON.stringify({failure:'unavailable'})
            const program = `(\#(expression))(JSON.parse(` + input + '))'
            sent = true
            return app.evaluateJavascript(program)
        } catch (error) {
            const failure = error.errorNumber === -1743 ? 'permission' : sent ? 'partial' : 'unavailable'
            return JSON.stringify({failure})
        }
    }
    """#
    }
}
