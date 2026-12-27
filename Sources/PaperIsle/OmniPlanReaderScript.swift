import Foundation
import IsleCore

enum OmniPlanReaderScript {
    static let maxBytes = 16 * Policy.mebibyte
    private static let input = Data("{}".utf8)

    /// Run one fixed Omni Automation expression inside OmniFocus, not a set of
    /// Apple events per row. Only the selected scalar fields leave the app.
    /// See https://omni-automation.com/omnifocus/database.html and
    /// https://omni-automation.com/omnifocus/tag.html
    static let query = #"""
    (() => {
        const maxCount = \#(PlanPolicy.maxRemote)
        const maxFolders = \#(OmniCatalog.maxFolders)
        const maxProjects = \#(OmniCatalog.maxProjects)
        const maxDirectoryTags = \#(OmniCatalog.maxTags)
        const maxDepth = \#(PlanPolicy.maxDepth)
        const maxTags = \#(PlanPolicy.maxTags)
        const maxRuleLength = \#(OmniRepeatRule.maxRuleLength)
        const maxEstimatedMinutes = \#(PlanCapacitySettings.estimatedRange.upperBound)
        const unnamedTask = '\#(OmniCatalog.unnamedTask)'
        const maxTitleBytes = \#(PlanPolicy.maxTitle * MemoryLayout<Unicode.Scalar>.size)
        const maxBytes = \#(maxBytes)
        const failure = reason => JSON.stringify({failure: reason})
        function count(list, limit) {
            const n = list.length
            if (!Number.isInteger(n) || n < 0) throw Error()
            if (n > limit) throw 'limit'
            return n
        }
        function identifier(item) {
            const id = item.id.primaryKey
            if (typeof id !== 'string' || !id.length) throw Error()
            return id
        }
        function reference(item) {
            return item === null ? null : identifier(item)
        }
        function taskParent(task, project) {
            const parent = task.parent
            if (parent === null) return null
            if (parent.project === null) return identifier(parent)
            // The project root is not a visible action group.
            if (identifier(parent.project) !== identifier(project)) throw Error()
            return null
        }
        // Bound intermediate storage. The pipe also checks UTF-8 bytes.
        let size = 0
        function encode(row) {
            const encoded = JSON.stringify(row)
            size += encoded.length
            if (size > maxBytes) throw 'limit'
            return encoded
        }
        function date(value) {
            if (value === null) return null
            const n = value.getTime()
            if (!Number.isFinite(n)) throw Error()
            return n
        }
        function projectStatus(value) {
            if (value == null) return null
            if (typeof Project !== 'undefined' && Project.Status) {
                const s = Project.Status
                if (value === s.Active) return 'active'
                if (value === s.OnHold) return 'onHold'
                if (value === s.Done) return 'done'
                if (value === s.Dropped) return 'dropped'
            }
            throw Error()
        }
        function projectSequential(node) {
            const seq = node.sequential
            const single = node.containsSingletonActions
            if (seq === undefined && single === undefined) return null
            if (typeof seq !== 'boolean') throw Error()
            if (single !== undefined && typeof single !== 'boolean') throw Error()
            return seq && single !== true
        }
        function taskAvailability(value) {
            if (value == null) return null
            if (typeof Task !== 'undefined' && Task.Status) {
                const s = Task.Status
                if (value === s.Available) return 'available'
                if (value === s.Next) return 'next'
                if (value === s.Blocked) return 'blocked'
                if (value === s.DueSoon) return 'dueSoon'
                if (value === s.Overdue) return 'overdue'
                if (value === s.Completed) return 'completed'
                if (value === s.Dropped) return 'dropped'
            }
            throw Error()
        }
        function estimated(value) {
            if (value == null) return null
            if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) throw Error()
            const minutes = Math.round(value)
            return (minutes >= 1 && minutes <= maxEstimatedMinutes) ? minutes : null
        }
        // Unknown OmniFocus schedules and anchors stay on the source task.
        // Swift checks the bounded ICS subset before caching any rule.
        function recurrence(rule) {
            if (rule == null || typeof Task === 'undefined') return null
            try {
                const schedules = Task.RepetitionScheduleType, anchors = Task.AnchorDateKey
                const mode = rule.scheduleType, key = rule.anchorDateKey
                if (!schedules || !anchors || mode == null || key == null) return null
                const schedule = mode === schedules.Regularly ? '\#(OmniRepeatRule.Schedule.regular.rawValue)' :
                    mode === schedules.FromCompletion ? '\#(OmniRepeatRule.Schedule.afterCompletion.rawValue)' : null
                const anchor = key === anchors.PlannedDate ? '\#(OmniRepeatRule.Anchor.planned.rawValue)' :
                    key === anchors.DueDate ? '\#(OmniRepeatRule.Anchor.due.rawValue)' : null
                if (!schedule || !anchor) return null
                const ruleString = rule.ruleString, catchUp = rule.catchUpAutomatically
                if (typeof catchUp !== 'boolean' || typeof ruleString !== 'string' ||
                    ruleString.length > maxRuleLength || !/^[A-Z0-9=;,]+$/.test(ruleString)) return null
                return {ruleString, schedule, anchor, catchUp}
            } catch (_) { return null }
        }
        function facet(item, project) {
            const path = [item.name.trim()]
            let container = project ? item.parentFolder : item.parent
            while (container !== null) {
                if (path.length >= maxDepth) throw 'limit'
                path.push(container.name.trim())
                container = container.parent
            }
            return {id: identifier(item), path: path.reverse()}
        }
        try {
            // Enumerate the database independently of task usage so an empty
            // folder or project still has its own persistent source identity.
            const allFolders = flattenedFolders, allProjects = flattenedProjects, allTags = flattenedTags
            const folderCount = count(allFolders, maxFolders)
            const projectCount = count(allProjects, maxProjects)
            const directoryTagCount = count(allTags, maxDirectoryTags)
            const folders = [], projects = [], directoryTags = []
            const mutuallyExclusiveTagIDs = [], droppedTagIDs = []
            const projectIDs = new Set()
            const tagMeta = Object.create(null)
            // Check presence only. Never read notes, attachments or API documentation.
            function observe(probe) {
                try { return probe() } catch (_) { return undefined }
            }
            const capabilities = {
                declarations: observe(() => typeof app !== 'undefined' && typeof app.getTypeScriptDeclarations === 'function'),
                perspectives: observe(() => typeof Perspective !== 'undefined' && !!Perspective.Custom)
            }
            let perspectiveHeader = ''
            const custom = capabilities.perspectives ? observe(() => Perspective.Custom.all) : null
            if (custom != null) {
                const total = count(custom, \#(OmniCatalog.maxPerspectives)), views = []
                for (let i = 0; i < total; ++i) {
                    const view = custom[i]
                    views.push(encode({id:view.identifier, name:view.name.trim()}))
                }
                perspectiveHeader = ',"perspectiveCount":' + total + ',"perspectives":[' + views.join(',') + ']'
            }
            function optionalDate(node, key) {
                const value = observe(() => node[key])
                return value == null ? undefined : date(value)
            }
            for (let i = 0; i < folderCount; ++i) {
                const node = allFolders[i]
                folders.push(encode({id: identifier(node), name: node.name.trim(), parentID: reference(node.parent)}))
            }
            for (let i = 0; i < projectCount; ++i) {
                const node = allProjects[i]
                const id = identifier(node)
                projectIDs.add(id)
                const projectRow = {id: id, name: node.name.trim(), folderID: reference(node.parentFolder)}
                const pStatus = projectStatus(node.status)
                if (pStatus !== null) projectRow.status = pStatus
                const pDue = node.dueDate == null ? null : date(node.dueDate)
                if (pDue !== null) projectRow.dueDate = pDue
                const pSeq = projectSequential(node)
                if (pSeq !== null) projectRow.sequential = pSeq
                projectRow.deferDate = optionalDate(node, 'deferDate')
                projectRow.addedAt = optionalDate(node, 'added') ?? optionalDate(observe(() => node.task) || {}, 'added')
                projectRow.revisionDate = optionalDate(node, 'modified') ?? optionalDate(observe(() => node.task) || {}, 'modified')
                projectRow.nativeReview = observe(() => 'markReviewed' in node ? typeof node.markReviewed === 'function' : undefined)
                projectRow.repeating = observe(() => 'repetitionRule' in node ? node.repetitionRule != null : undefined)
                projectRow.nextReviewDate = optionalDate(node, 'nextReviewDate')
                projectRow.lastReviewDate = optionalDate(node, 'lastReviewDate')
                projectRow.completedByChildren = observe(() => node.completedByChildren)
                const interval = observe(() => node.reviewInterval)
                if (interval != null) projectRow.reviewInterval = {steps:interval.steps, unit:interval.unit}
                projects.push(encode(projectRow))
            }
            for (let i = 0; i < directoryTagCount; ++i) {
                const tag = allTags[i]
                directoryTags.push(encode(facet(tag, false)))
                const isExclusive = tag.childrenAreMutuallyExclusive === true
                if (!i) capabilities.exclusive = observe(() => typeof tag.childrenAreMutuallyExclusive === 'boolean')
                const isDropped = typeof Tag !== 'undefined' && Tag.Status && Tag.Status.Dropped != null && tag.status === Tag.Status.Dropped
                const state = observe(() => tag.status)
                const states = typeof Tag !== 'undefined' && Tag.Status
                const meta = {allowsNextAction:observe(() => tag.allowsNextAction)}
                if (state != null && states) {
                    if (isDropped) meta.status = 'dropped'
                    else if (state === states.OnHold) meta.status = 'onHold'
                    else if (state === states.Active) meta.status = 'active'
                    else return failure('invalid')
                }
                if (meta.status != null || meta.allowsNextAction != null) tagMeta[identifier(tag)] = meta
                if (isExclusive || isDropped) {
                    const tagID = encode(identifier(tag))
                    if (isExclusive) mutuallyExclusiveTagIDs.push(tagID)
                    if (isDropped) droppedTagIDs.push(tagID)
                }
            }
            const tasks = flattenedTasks
            const taskCount = count(tasks, maxCount + projectCount)
            const items = []
            for (let i = 0; i < taskCount; ++i) {
                const task = tasks[i]
                // Only the invisible project root has its own project object.
                const root = task.project
                if (root !== null) {
                    if (!projectIDs.has(identifier(root))) return failure('invalid')
                    continue
                }
                if (items.length >= maxCount) return failure('limit')
                const assigned = task.tags
                const tagCount = count(assigned, maxTags)
                const tags = []
                for (let j = 0; j < tagCount; ++j) tags.push(facet(assigned[j], false))
                const project = task.containingProject
                let planned
                try {
                    // Older OmniFocus versions lack this property altogether.
                    // Never substitute a defer or due date for a planned day.
                    const value = task.plannedDate
                    planned = value === undefined ? null : date(value)
                    if (!items.length) {
                        capabilities.planned = value !== undefined
                        capabilities.deferred = observe(() => 'deferDate' in task)
                        capabilities.sequential = observe(() => typeof task.sequential === 'boolean')
                        capabilities.autoComplete = observe(() => typeof task.completedByChildren === 'boolean')
                        capabilities.drop = observe(() => typeof task.drop === 'function')
                        capabilities.notes = observe(() => 'note' in task)
                        capabilities.append = observe(() => typeof task.appendStringToNote === 'function')
                    }
                } catch (_) { return failure('planned') }
                const completed = task.completed
                if (typeof completed !== 'boolean') return failure('invalid')
                const ownCompletion = date(task.completionDate)
                if (!completed && ownCompletion !== null) return failure('invalid')
                // OmniFocus can complete an action through its parent without
                // changing the action's own completion date. Preserve explicit
                // dates and never count dropped children as completed.
                const effectiveCompletion = task.effectiveCompletionDate
                const completedAt = ownCompletion ?? (effectiveCompletion == null ? null : date(effectiveCompletion))
                // A later project drop must not erase an action's own earlier
                // completion. Explicit drops still win over inherited completion.
                const inheritedDrop = task.effectiveDropDate == null ? null : date(task.effectiveDropDate)
                const dropped = date(task.dropDate) !== null ||
                    (inheritedDrop !== null && (ownCompletion === null || ownCompletion > inheritedDrop))
                const revision = task.modified
                const rule = task.repetitionRule
                const past = task.isPastOccurrence
                if (past !== undefined && typeof past !== 'boolean') return failure('invalid')
                // Some versions expose history through the occurrence ID only.
                const taskID = identifier(task)
                const rawTitle = task.name
                if (typeof rawTitle !== 'string' || rawTitle.length > maxTitleBytes) return failure('invalid')
                const displayTitle = rawTitle.trim().replace(/[\t\n\v\f\r\u0085\u2028\u2029]+/g, ' ') || unnamedTask
                const availability = taskAvailability(task.taskStatus)
                const row = {
                    id: taskID,
                    parentID: taskParent(task, project),
                    title: displayTitle,
                    displayOnly: rawTitle !== displayTitle,
                    project: project === null ? null : facet(project, true),
                    tags: tags,
                    planned: planned,
                    due: date(task.dueDate),
                    completionState: {
                        repeating: rule != null,
                        past: past === true || /\.[0-9]+$/.test(taskID),
                        modified: revision == null ? null : date(revision),
                        recurrence: recurrence(rule)
                    },
                    completed: dropped ? null : completedAt,
                    status: dropped ? 'dropped' : (completed || completedAt !== null) ? 'completed' : 'open'
                }
                if (availability !== null) {
                    const flagged = task.flagged === undefined ? false : task.flagged
                    if (typeof flagged !== 'boolean') return failure('invalid')
                    const sequential = task.sequential === undefined ? false : task.sequential
                    if (typeof sequential !== 'boolean') return failure('invalid')
                    row.taskMeta = {
                        estimatedMinutes: estimated(task.estimatedMinutes),
                        addedAt: optionalDate(task, 'added'),
                        effectiveDeferDate: optionalDate(task, 'effectiveDeferDate'),
                        effectiveDueDate: optionalDate(task, 'effectiveDueDate'),
                        completedByChildren: observe(() => task.completedByChildren),
                        deferDate: task.deferDate == null ? null : date(task.deferDate),
                        flagged: flagged,
                        availability: availability,
                        sequential: sequential
                    }
                }
                items.push(encode(row))
            }
            return '{"capabilities":' + encode(capabilities) + perspectiveHeader + ',"tagMeta":' + encode(tagMeta) +
                   ',"folderCount":' + folderCount + ',"folders":[' + folders.join(',') +
                   '],"projectCount":' + projectCount + ',"projects":[' + projects.join(',') +
                   '],"tagCount":' + directoryTagCount + ',"tags":[' + directoryTags.join(',') +
                   '],"mutuallyExclusiveTagIDs":[' + mutuallyExclusiveTagIDs.join(',') +
                   '],"droppedTagIDs":[' + droppedTagIDs.join(',') +
                   '],"count":' + items.length + ',"items":[' + items.join(',') + ']}'
        } catch (error) {
            return failure(error === 'limit' ? 'limit' : 'invalid')
        }
    })()
    """#

    static let source = wrapper(query)
    static func wrapper(_ query: String) -> String {
        #"""
    function run() {
        try {
            const app = Application('\#(OmniFocusScript.bundleID)')
            if (!app.defaultDocument.id()) return JSON.stringify({failure: 'unavailable'})
            return app.evaluateJavascript(String.raw`\#(query)`)
        } catch (error) {
            return JSON.stringify({failure: error.errorNumber === -1743 ? 'permission' : 'unavailable'})
        }
    }
    """#
    }

    static func run() throws -> Data {
        do { return try OmniFocusScript.run(input, source: source, outputLimit: maxBytes) }
        catch { throw OmniPlanReader.Failure.unavailable }
    }
}
