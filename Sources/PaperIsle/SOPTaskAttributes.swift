import Foundation
import IsleCore

/// Ephemeral, whitelisted creation fields. The SOP dispatch guard owns the
/// project and parent. A template cannot change either destination.
struct SOPTaskAttributes: Codable, Equatable, Sendable {
    let title: String
    // Names belong to the reviewed snapshot. The journal stores only the
    // field digest, including this path, so a resumed ID cannot change scope.
    let selectedTags: [PlanFacet]?
    let tagIDs: [String]
    let planned: Date?
    let due: Date?
    let estimatedMinutes: Int?
    let flagged: Bool?

    private enum Rule {
        static let unsupported = Problem("已完成、跳过、推迟、重复或未知属性不能用于创建任务。")
        static let relative = Problem("请用项目模板展开相对日期，提交时只接受绝对日期。")
        static let time = Problem("日期超出范围或该时刻在当前时区不存在、存在两次。")
        static let adjacentDays = [-1, 1]
        static let tags = Problem("标签不存在、重名或不可用，请同步后指定唯一的活动标签或完整路径。")
        static func explain(_ problem: Problem, at line: Int) -> Problem {
            Problem("第 \(line) 行，\(problem.message)")
        }
    }

    /// A resolver belongs to exactly one immutable snapshot and one synchronous
    /// pass. Never carry it across a dispatch, sync or approval boundary.
    struct Resolver {
        fileprivate let catalog: OmniCatalog
        fileprivate let zone: TimeZone
        fileprivate let tasks: Set<String>?
        private var directory: TagIndex?
        private var selections = [[String]: [PlanFacet]]()

        init(catalog: OmniCatalog, zone: TimeZone, indexTasks: Bool = true) {
            self.catalog = catalog
            self.zone = zone
            tasks = indexTasks ? Set(catalog.taskIDs) : nil
        }

        fileprivate mutating func resolve(_ names: [String]) throws -> [PlanFacet] {
            guard !names.isEmpty else { return [] }
            if let tags = selections[names] { return tags }
            if directory == nil { directory = try TagIndex(catalog) }
            guard let directory else { throw Rule.tags }
            let tags = try directory.resolve(names, catalog: catalog)
            selections[names] = tags
            return tags
        }
    }

    init(_ node: SOPOutline.Node, catalog: OmniCatalog, zone: TimeZone) throws {
        var resolver = Resolver(catalog: catalog, zone: zone, indexTasks: false)
        try self.init(node, resolver: &resolver)
    }

    init(_ node: SOPOutline.Node, resolver: inout Resolver) throws {
        let fields = try Self.parse(node)
        title = fields.title
        estimatedMinutes = fields.minutes
        flagged = fields.flagged ? true : nil
        do {
            planned = try fields.planned.map { try Self.resolve($0, zone: resolver.zone) }
            due = try fields.due.map { try Self.resolve($0, zone: resolver.zone) }
            selectedTags = fields.tags.isEmpty ? nil : try resolver.resolve(fields.tags)
            tagIDs = selectedTags?.map(\.id) ?? []
            try validate()
        } catch let problem as Problem {
            throw Rule.explain(problem, at: node.line)
        }
    }

    static func title(_ node: SOPOutline.Node) throws -> String {
        try parse(node).title
    }

    private static func parse(_ node: SOPOutline.Node) throws -> TaskPaperFields {
        let fields = try TaskPaperFields(node.title, line: node.line)
        guard !node.skipped, !node.done, !fields.done, fields.deferred == nil, fields.warnings.isEmpty
        else { throw Rule.explain(Rule.unsupported, at: node.line) }
        return fields
    }

    func validate() throws {
        try PlanPolicy.check(title, SOPOutline.Policy.field, limit: PlanPolicy.maxTitle)
        try PlanPolicy.validateDate(planned)
        try PlanPolicy.validateDate(due)
        if let planned, let due, planned > due { throw PlanDeadline.exceeded }
        guard tagIDs.count <= PlanPolicy.maxTags, (selectedTags?.count ?? .zero) == tagIDs.count,
              (selectedTags?.map(\.id) ?? []) == tagIDs else { throw Rule.tags }
        for tag in selectedTags ?? [] { try tag.validate() }
        guard tagIDs.allSatisfy(SOPRun.validID),
              Set(tagIDs).count == tagIDs.count,
              estimatedMinutes.map(PlanCapacitySettings.estimatedRange.contains) != false
        else { throw PlanPolicy.invalid }
    }

    func apply(to values: inout OmniTaskValues) {
        values.title = title
        values.tagIDs = tagIDs
        values.planned = planned
        values.due = due
        values.estimatedMinutes = estimatedMinutes
        values.flagged = flagged
    }

    func matches(_ values: OmniTaskValues) -> Bool {
        !values.completed && values.recurrence == nil && title.utf8.elementsEqual(values.title.utf8) &&
            values.tagIDs.count == tagIDs.count && Set(values.tagIDs) == Set(tagIDs) &&
            values.planned == planned && values.due == due && values.estimatedMinutes == estimatedMinutes &&
            (values.flagged ?? false) == (flagged ?? false)
    }

    func matches(_ record: OmniPlanRecord, catalog: OmniCatalog) -> Bool {
        matches(record, resolver: Resolver(catalog: catalog, zone: .current, indexTasks: false))
    }

    func matches(_ record: OmniPlanRecord, resolver: Resolver) -> Bool {
        guard record.status == .open, record.completed == nil,
              record.planned == resolver.catalog.plannedDates?[record.id] else { return false }
        return matches(record.id, title: record.title, tags: record.tags, due: record.due, resolver: resolver)
    }

    func matches(_ item: PlanItem, catalog: OmniCatalog) -> Bool {
        matches(item, resolver: Resolver(catalog: catalog, zone: .current, indexTasks: false))
    }

    func matches(_ item: PlanItem, resolver: Resolver) -> Bool {
        guard item.origin == .omniFocus, !item.missing, item.status == .todo,
              item.completed == nil, let id = item.remoteID else { return false }
        // item.planned may be a local override or a midnight bucket. Only the
        // catalog preserves the exact remote instant.
        return matches(id, title: item.title, tags: item.tags, due: item.due, resolver: resolver)
    }

    private func matches(_ id: String, title: String, tags: [PlanFacet], due: Date?, resolver: Resolver) -> Bool {
        let catalog = resolver.catalog
        let meta = catalog.taskMeta?[id]
        guard SOPRun.validID(id), resolver.tasks?.contains(id) ?? catalog.taskIDs.contains(id), catalog.supportsWriting,
              catalog.displayOnly?.contains(id) == false, catalog.completionStates?[id]?.repeating != true,
              ExistingTaskLink.isCurrent(id, catalog: catalog), meta?.deferDate == nil else { return false }
        return matches(OmniTaskValues(title: title, projectID: nil, parentID: nil, tagIDs: tags.map(\.id),
                                      planned: catalog.plannedDates?[id], due: due, completed: false,
                                      estimatedMinutes: meta?.estimatedMinutes, flagged: meta?.flagged))
    }

    private struct TagIndex {
        private var byName = [String: PlanFacet]()
        private var paths = [[String]: PlanFacet]()
        private var ambiguous = Set<String>()

        init(_ catalog: OmniCatalog) throws {
            guard let tags = catalog.tags, catalog.tagMeta != nil else { throw Rule.tags }
            _ = try OmniCatalog.tagPaths(tags)
            for tag in tags {
                try Task.checkCancellation()
                paths[tag.path] = tag
                let name = Organization.key(tag.name)
                register(name, tag: tag)
                if tag.path.count > OmniWritePolicy.one { register(Organization.key(tag.fullName), tag: tag) }
            }
        }

        private mutating func register(_ key: String, tag: PlanFacet) {
            if let prior = byName.updateValue(tag, forKey: key), prior.id != tag.id { ambiguous.insert(key) }
        }

        func resolve(_ names: [String], catalog: OmniCatalog) throws -> [PlanFacet] {
            var ancestry = [String: PlanFacet]()
            let selected = try names.map { name -> PlanFacet in
                let key = Organization.key(name)
                guard !ambiguous.contains(key), let tag = byName[key] else { throw Rule.tags }
                for index in tag.path.indices {
                    guard let parent = paths[Array(tag.path[...index])], SOPRun.validID(parent.id),
                          catalog.tagMeta?[parent.id]?.status == .active,
                          catalog.droppedTagIDs?.contains(parent.id) != true else { throw Rule.tags }
                    ancestry[parent.id] = parent
                }
                return tag
            }
            // The picker checks selected tags, their dropped ancestors and
            // exclusive parents. Include all of those, retaining both ID sets.
            var scoped = catalog
            scoped.tags = Array(ancestry.values)
            try scoped.checkTagSelection(selected.map(\.id))
            return selected
        }
    }

    private static func resolve(_ text: String, zone: TimeZone) throws -> Date {
        guard let components = TaskPaperFields.absoluteComponents(text),
              let hour = components.hour, let minute = components.minute, let second = components.second
        else { throw Rule.relative }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        guard components.isValidDate(in: calendar), let local = calendar.date(from: components),
              let first = calendar.date(bySettingHour: hour, minute: minute, second: second, of: local,
                                        matchingPolicy: .strict, repeatedTimePolicy: .first),
              calendar.date(first, matchesComponents: components),
              first == calendar.date(bySettingHour: hour, minute: minute, second: second, of: local,
                                     matchingPolicy: .strict, repeatedTimePolicy: .last)
        else { throw Rule.time }
        // A repeated interval can be shorter than an hour. Check both offsets
        // explicitly even when Calendar's two search policies agree.
        let offset = zone.secondsFromGMT(for: first)
        for delta in Rule.adjacentDays {
            guard let day = calendar.date(byAdding: .day, value: delta, to: first) else { throw Rule.time }
            let difference = offset - zone.secondsFromGMT(for: day)
            if difference != .zero {
                let other = first.addingTimeInterval(TimeInterval(difference))
                guard !calendar.date(other, matchesComponents: components) else { throw Rule.time }
            }
        }
        try PlanPolicy.validateDate(first)
        return first
    }
}
