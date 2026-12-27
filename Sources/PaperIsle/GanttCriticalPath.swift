import Foundation
import IsleCore

/// Civil days with inclusive end dates. An explicit plan day is a lower
/// bound. Each connected component sets its own finish, never a global one.
struct GanttCriticalPath: Sendable {
    private static let unit = 1
    struct Job: Sendable {
        let start: Date
        let duration: Int
    }

    struct Timing: Equatable, Sendable {
        let earlyStart: Date
        let earlyEnd: Date
        let lateStart: Date
        let lateEnd: Date
        let slack: Int
        var critical: Bool { slack == .zero }
    }

    enum Mark: Equatable, Sendable {
        case timed(Timing), incomplete
        var label: String {
            switch self {
            case .incomplete: "资料不足"
            case .timed(let timing): timing.critical ? "关键" : "时差 \(timing.slack) 天"
            }
        }
        var detail: String {
            switch self {
            case .incomplete: return "依赖不完整、任务缺少日期或工期，或无法推演当前路径。"
            case .timed(let timing):
                let first = timing.earlyStart.formatted(date: .numeric, time: .omitted)
                let last = timing.earlyEnd.formatted(date: .numeric, time: .omitted)
                let latest = timing.lateStart.formatted(date: .numeric, time: .omitted)
                let finish = timing.lateEnd.formatted(date: .numeric, time: .omitted)
                return "\(label) · 最早 \(first) 至 \(last) · 最晚 \(latest) 至 \(finish) · 总时差 \(timing.slack) 天"
            }
        }
    }

    let marks: [UUID:Mark]
    let criticalCount: Int
    let incompleteCount: Int

    init(listing: GanttListing, graph: GanttDependencyGraph, lags: [UUID:Int], catalog: OmniCatalog?) throws {
        var jobs = [UUID:Job]()
        for case let .task(row, _) in listing.lines {
            try Task.checkCancellation()
            guard !row.hasChildren, !row.item.missing, row.item.status == .todo || row.item.status == .doing,
                  let span = row.scheduleSpan, row.isMilestone || row.item.durationDays != nil ||
                    PlanTimeModel.effectiveEstimatedMinutes(for: row.item, catalog: catalog) != nil else { continue }
            jobs[row.id] = Job(start: span.startDay, duration: span.durationDays)
        }
        try self.init(visible: listing.visibleTaskIDs, jobs: jobs, graph: graph, lags: lags)
    }

    init(visible: Set<UUID>, jobs: [UUID:Job], graph: GanttDependencyGraph,
         lags: [UUID:Int], calendar: Calendar = PlanPolicy.calendar) throws {
        guard visible.count <= PlanPolicy.maxItems, jobs.count <= PlanPolicy.maxItems,
              lags.count <= PlanDependencyValidator.maxDependencies,
              lags.values.allSatisfy(GanttLagPolicy.days.contains),
              Set(lags.keys).isSubset(of: Set(graph.edges.compactMap(\.explicitID))) else { throw PlanPolicy.invalid }
        var result = [UUID:Mark](), touched = Set<UUID>()
        var critical = Int.zero, unavailable = Int.zero
        for root in visible where !touched.contains(root) {
            try Task.checkCancellation()
            guard graph.outgoing[root] != nil || graph.incoming[root] != nil else { continue }
            var nodes = [root], head = Int.zero, complete = true
            touched.insert(root)
            while head < nodes.count {
                try Task.checkCancellation()
                let id = nodes[head]
                head += Self.unit
                if jobs[id] == nil { complete = false }
                let neighbours = (graph.outgoing[id] ?? []).map(\.successorID) +
                    (graph.incoming[id] ?? []).map(\.predecessorID)
                for next in neighbours {
                    guard visible.contains(next) else { complete = false; continue }
                    if touched.insert(next).inserted { nodes.append(next) }
                }
            }
            if complete, let times = try Self.schedule(nodes, jobs: jobs, graph: graph, lags: lags, calendar: calendar) {
                for (id, timing) in times {
                    result[id] = .timed(timing)
                    if timing.critical { critical += Self.unit }
                }
            } else {
                unavailable += nodes.count
                for id in nodes { result[id] = .incomplete }
            }
        }
        marks = result
        criticalCount = critical
        incompleteCount = unavailable
    }

    private static func schedule(_ nodes: [UUID], jobs: [UUID:Job], graph: GanttDependencyGraph,
                                 lags: [UUID:Int], calendar: Calendar) throws -> [UUID:Timing]? {
        func shift(_ date: Date, _ days: Int) -> Date? {
            guard let next = calendar.date(byAdding: .day, value: days, to: date),
                  (try? PlanPolicy.validateDate(next)) != nil else { return nil }
            return calendar.startOfDay(for: next)
        }
        func gap(_ edge: GanttDependencyEdge) -> Int {
            GanttLagPolicy.followingDay + (edge.explicitID.flatMap { lags[$0] } ?? .zero)
        }
        var remaining = [UUID:Int](), order = [UUID]()
        var starts = [UUID:Date](), ends = [UUID:Date]()
        for id in nodes {
            guard let job = jobs[id], PlanCapacitySettings.durationDaysRange.contains(job.duration),
                  (try? PlanPolicy.validateDate(job.start)) != nil else { return nil }
            starts[id] = calendar.startOfDay(for: job.start)
            if let links = graph.incoming[id] { remaining[id] = links.count } else { order.append(id) }
        }
        var head = Int.zero
        while head < order.count {
            try Task.checkCancellation()
            let id = order[head]
            head += Self.unit
            guard let job = jobs[id], let start = starts[id],
                  let end = shift(start, job.duration - GanttLagPolicy.followingDay) else { return nil }
            ends[id] = end
            for edge in graph.outgoing[id] ?? [] {
                let next = edge.successorID
                guard let count = remaining[next], count > .zero, let original = starts[next],
                      let floor = shift(end, gap(edge)) else { return nil }
                starts[next] = max(original, floor)
                remaining[next] = count - Self.unit
                if remaining[next] == .zero { order.append(next) }
            }
        }
        guard order.count == nodes.count, let finish = ends.values.max() else { return nil }
        var result = [UUID:Timing]()
        for id in order.reversed() {
            try Task.checkCancellation()
            guard let job = jobs[id], let first = starts[id], let end = ends[id] else { return nil }
            var latestEnd = finish
            for edge in graph.outgoing[id] ?? [] {
                guard let successor = result[edge.successorID], let limit = shift(successor.lateStart, -gap(edge))
                else { return nil }
                latestEnd = min(latestEnd, limit)
            }
            guard let latestStart = shift(latestEnd, GanttLagPolicy.followingDay - job.duration),
                  let slack = calendar.dateComponents([.day], from: first, to: latestStart).day, slack >= .zero
            else { return nil }
            result[id] = Timing(earlyStart: first, earlyEnd: end, lateStart: latestStart, lateEnd: latestEnd, slack: slack)
        }
        return result
    }
}
