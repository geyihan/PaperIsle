import Foundation
import IsleCore
import IslePlanning
import SwiftUI

enum ProjectPeriodHistory {
    enum Copy {
        static let globalButton = "历史复盘"
        static let projectButton = "历史周期"
        static let readOnlyHint = "只读历史档案，仅展示当前范围内的记录。"
        static let adoptDates = "采用日期"
        static let close = "关闭"
        static let noGoals = "暂无目标"
        static let commitmentsLabel = "承诺"
        static let settlementsLabel = "周结算"
        static let weeklyReviewLabel = "周复盘"
        static let summaryLabel = "总结"
        static let lessonsLabel = "教训"
        static let nextFocusLabel = "下轮重点"
        static let unavailable = "历史周期暂不可用"
        static let stale = "历史档案已变化，请关闭后重试"
    }

    struct DateRange: Equatable, Sendable {
        let start: Date
        let lastDay: Date
    }

    struct NoteEntry: Identifiable, Equatable, Sendable {
        let weekIndex: Int
        let text: String
        var id: Int { weekIndex }
    }

    struct ReviewEntry: Identifiable, Equatable, Sendable {
        let id: Int
        let summary: String?
        let lessons: String?
        let nextFocus: String?
    }

    struct CycleEntry: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let startDayKey: String
        let lastDayKey: String
        let sortStart: Date
        let sortLastDay: Date
        let selectionRange: DateRange?
        let goalTitles: [String]
        let commitmentCount: Int
        let settlementCount: Int
        let reviewNotes: [NoteEntry]
        let reviews: [ReviewEntry]
    }

    struct Projection: Equatable, Sendable {
        let cycles: [CycleEntry]
        static let empty = Projection(cycles: [])
    }

    private struct TaskIdentity: Hashable, Sendable {
        let taskID: UUID
        let reviewIdentity: UUID
        let origin: GoalSourceOrigin
        let remoteID: String?
    }

    static func project(document: GoalArchiveDocument, projectID: String?, items: [PlanItem], targetTimeZone: TimeZone) -> Projection {
        if let projectID, !isValidProjectID(projectID) || items.count > PlanPolicy.maxItems { return .empty }
        let goalsByCycle = Dictionary(grouping: document.goals, by: \.cycleID)
        let linkedByCycle = projectID.map { matchingGoalIDs(document: document, projectID: $0, items: items) } ?? [:]
        let commitmentsByCycle = projectID == nil ? Dictionary(grouping: document.commitments, by: \.cycleID) : [:]
        let settlementsByCycle = projectID == nil ? Dictionary(grouping: document.settlements, by: \.cycleID) : [:]
        let reviewsByCycle = projectID == nil ? Dictionary(grouping: document.reviews, by: \.cycleID) : [:]
        var entries: [CycleEntry] = []
        entries.reserveCapacity(document.cycles.count)
        for cycle in document.cycles {
            guard let sourceZone = try? GoalCyclePolicy.validateTimeZone(cycle.timeZoneID),
                  let bounds = try? GoalCycleCalendar.executionBounds(for: cycle),
                  bounds.lastDay >= bounds.start else { continue }
            let cycleGoals = goalsByCycle[cycle.id] ?? []
            let goalTitles: [String]
            if let projectID {
                let linked = linkedByCycle[cycle.id] ?? []
                goalTitles = cycleGoals.filter { $0.linkedProjectIDs.contains(projectID) || linked.contains($0.id) }.map(\.title)
                if goalTitles.isEmpty { continue }
            } else {
                goalTitles = cycleGoals.map(\.title)
            }
            let range: DateRange?
            if let start = localCalendarDay(bounds.start, from: sourceZone, to: targetTimeZone),
               let lastDay = localCalendarDay(bounds.lastDay, from: sourceZone, to: targetTimeZone),
               lastDay >= start {
                range = DateRange(start: start, lastDay: lastDay)
            } else { range = nil }
            let settlements = settlementsByCycle[cycle.id] ?? []
            let notes = projectID == nil ? settlements.compactMap { s in nonEmpty(s.reviewNote).map { NoteEntry(weekIndex: s.weekIndex, text: $0) } }.sorted { $0.weekIndex < $1.weekIndex } : []
            let reviews: [ReviewEntry] = projectID == nil ? (reviewsByCycle[cycle.id] ?? []).enumerated().compactMap { offset, record in
                let s = nonEmpty(record.summaryText), l = nonEmpty(record.lessonsText), n = nonEmpty(record.nextFocusText)
                guard s != nil || l != nil || n != nil else { return nil }
                return ReviewEntry(id: offset, summary: s, lessons: l, nextFocus: n)
            } : []
            entries.append(CycleEntry(
                id: cycle.id, title: cycle.title,
                startDayKey: GoalCycleCalendar.formatDayKey(bounds.start, in: sourceZone),
                lastDayKey: GoalCycleCalendar.formatDayKey(bounds.lastDay, in: sourceZone),
                sortStart: bounds.start, sortLastDay: bounds.lastDay, selectionRange: range,
                goalTitles: goalTitles, commitmentCount: projectID == nil ? (commitmentsByCycle[cycle.id]?.count ?? 0) : 0,
                settlementCount: projectID == nil ? settlements.count : 0, reviewNotes: notes, reviews: reviews
            ))
        }
        entries.sort {
            if $0.sortStart != $1.sortStart { return $0.sortStart > $1.sortStart }
            if $0.sortLastDay != $1.sortLastDay { return $0.sortLastDay > $1.sortLastDay }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.id.uuidString < $1.id.uuidString
        }
        return Projection(cycles: entries)
    }

    static func localCalendarDay(_ date: Date, from sourceZone: TimeZone, to targetZone: TimeZone) -> Date? {
        let parts = GoalCycleCalendar.calendar(in: sourceZone).dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        var target = PlanPolicy.calendar
        target.timeZone = targetZone
        guard let rebuilt = target.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let check = target.dateComponents([.year, .month, .day], from: rebuilt)
        return (check.year == year && check.month == month && check.day == day) ? rebuilt : nil
    }

    private static func isValidProjectID(_ id: String) -> Bool {
        !id.isEmpty && id != PlanProjection.unassigned && TaskLinkPolicy.validID(id)
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func matchingGoalIDs(document: GoalArchiveDocument, projectID: String, items: [PlanItem]) -> [UUID: Set<UUID>] {
        var visible = Set<TaskIdentity>()
        visible.reserveCapacity(items.count)
        for item in items where !item.missing && item.project?.id == projectID {
            guard let origin = GoalSourceOrigin(rawValue: item.origin.rawValue) else { continue }
            visible.insert(TaskIdentity(taskID: item.id, reviewIdentity: item.reviewIdentity, origin: origin, remoteID: item.remoteID))
        }
        guard !visible.isEmpty else { return [:] }
        var result: [UUID: Set<UUID>] = [:]
        for link in document.links where link.isActive {
            let key = TaskIdentity(taskID: link.taskID, reviewIdentity: link.reviewIdentity, origin: link.origin, remoteID: link.remoteID)
            if visible.contains(key) { result[link.cycleID, default: []].insert(link.goalID) }
        }
        return result
    }
}

struct ProjectPeriodHistoryButton: View {
    private typealias Copy = ProjectPeriodHistory.Copy
    private struct RequestKey: Equatable, Sendable {
        let home: URL
        let projectID: String?
        let timeZoneID: String
        let items: [PlanItem]
    }
    private enum Outcome: Sendable {
        case empty, unavailable
        case ready(ProjectPeriodHistory.Projection, GoalArchive.Snapshot)
    }
    private struct Loaded: Sendable { let key: RequestKey; let outcome: Outcome }

    private let home: URL
    private let projectID: String?
    private let items: [PlanItem]
    private let onSelect: ((Date, Date) -> Void)?
    @UIState private var loaded: Loaded?
    @UIState private var isSheetPresented = false
    @UIState private var isStale = false
    @UIState private var isChecking = false
    @UIState private var checkError: String?

    init(home: URL, projectID: String?, items: [PlanItem], onSelect: ((Date, Date) -> Void)?) {
        self.home = home; self.projectID = projectID; self.items = items; self.onSelect = onSelect
    }

    var body: some View {
        let key = RequestKey(home: home, projectID: projectID, timeZoneID: TimeZone.current.identifier, items: items)
        let current = loaded?.key == key ? loaded?.outcome : nil
        ZStack {
            switch current {
            case let .ready(projection, snapshot) where !projection.cycles.isEmpty:
                Button(key.projectID == nil ? Copy.globalButton : Copy.projectButton) {
                    isStale = false; checkError = nil; isSheetPresented = true
                }
                .sheet(isPresented: Binding(get: { isSheetPresented && loaded?.key == key }, set: { isSheetPresented = $0 })) {
                    historySheet(projection: projection, snapshot: snapshot, key: key)
                }
            case .unavailable:
                Label(Copy.unavailable, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
            case .none, .empty, .ready:
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .onChange(of: key) { _, _ in isSheetPresented = false; isStale = false; isChecking = false; checkError = nil }
        .task(id: key) { await load(for: key) }
    }

    private func historySheet(projection: ProjectPeriodHistory.Projection, snapshot: GoalArchive.Snapshot, key: RequestKey) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(key.projectID == nil ? Copy.globalButton : Copy.projectButton).font(.headline)
                Spacer()
                Button(Copy.close) { isSheetPresented = false }
            }
            Text(Copy.readOnlyHint).font(.caption).foregroundStyle(.secondary)
            if let checkError { Label(checkError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(projection.cycles) { cycle in
                        DisclosureGroup {
                            cycleDetails(cycle, key: key, snapshot: snapshot)
                        } label: {
                            HStack {
                                Text(cycle.title).font(.subheadline.weight(.medium))
                                Spacer()
                                Text("\(cycle.startDayKey) 至 \(cycle.lastDayKey)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(16).frame(minWidth: 420, minHeight: 320)
        .task(id: key) {
            if await verifyFresh(snapshot: snapshot, home: key.home) == false { isStale = true; checkError = Copy.stale }
        }
    }

    @ViewBuilder
    private func cycleDetails(_ cycle: ProjectPeriodHistory.CycleEntry, key: RequestKey, snapshot: GoalArchive.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if cycle.goalTitles.isEmpty {
                Text(Copy.noGoals).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(cycle.goalTitles.enumerated()), id: \.offset) { _, title in Text("• \(title)").font(.callout) }
            }
            if key.projectID == nil {
                Text("\(Copy.commitmentsLabel)：\(cycle.commitmentCount) · \(Copy.settlementsLabel)：\(cycle.settlementCount)")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(cycle.reviewNotes) { note in Text("\(Copy.weeklyReviewLabel) W\(note.weekIndex)：\(note.text)").font(.caption) }
                ForEach(cycle.reviews) { review in
                    if let s = review.summary { Text("\(Copy.summaryLabel)：\(s)").font(.caption) }
                    if let l = review.lessons { Text("\(Copy.lessonsLabel)：\(l)").font(.caption) }
                    if let n = review.nextFocus { Text("\(Copy.nextFocusLabel)：\(n)").font(.caption) }
                }
            } else if let onSelect, let range = cycle.selectionRange {
                Button(Copy.adoptDates) { Task { await adopt(range, snapshot: snapshot, key: key, onSelect: onSelect) } }
                    .disabled(isStale || isChecking)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
    }

    private func load(for key: RequestKey) async {
        let worker = Task.detached(priority: .utility) { () throws -> Outcome in
            try Task.checkCancellation()
            guard let targetZone = TimeZone(identifier: key.timeZoneID) else { throw GoalArchivePolicy.unavailable }
            let archive = GoalArchive(home: key.home)
            let snapshot = try archive.read()
            try Task.checkCancellation()
            if snapshot.isEmpty { return .empty }
            let projection = ProjectPeriodHistory.project(document: snapshot.document, projectID: key.projectID, items: key.items, targetTimeZone: targetZone)
            try Task.checkCancellation()
            try archive.check(snapshot)
            return .ready(projection, snapshot)
        }
        do {
            let outcome = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            loaded = Loaded(key: key, outcome: outcome)
        } catch is CancellationError { return }
        catch { guard !Task.isCancelled else { return }; loaded = Loaded(key: key, outcome: .unavailable) }
    }

    private func verifyFresh(snapshot: GoalArchive.Snapshot, home: URL) async -> Bool? {
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            try GoalArchive(home: home).check(snapshot)
        }
        do {
            try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            return Task.isCancelled ? nil : true
        } catch is CancellationError { return nil }
        catch { return Task.isCancelled ? nil : false }
    }

    private func adopt(_ range: ProjectPeriodHistory.DateRange, snapshot: GoalArchive.Snapshot, key: RequestKey, onSelect: (Date, Date) -> Void) async {
        guard !isChecking, !isStale, isSheetPresented, loaded?.key == key else { return }
        isChecking = true
        defer { isChecking = false }
        guard let fresh = await verifyFresh(snapshot: snapshot, home: key.home) else { return }
        guard fresh else { isStale = true; checkError = Copy.stale; return }
        guard isSheetPresented, !isStale, loaded?.key == key else { return }
        onSelect(range.start, range.lastDay)
        isSheetPresented = false
    }
}
