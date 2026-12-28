import Foundation
import CryptoKit
import IsleCore

/// Preferences rank feasible times. Only the mode and an explicit minimum
/// constrain a plan. A preferred part of the day never expands availability.
struct SmartSlotOptions: Equatable, Codable, Sendable {
    enum Mode: String, CaseIterable, Codable, Sendable {
        case automatic, continuous, split
        var label: String {
            switch self {
            case .automatic: "自动"
            case .continuous: "连续"
            case .split: "分段"
            }
        }
    }

    enum Period: String, CaseIterable, Codable, Sendable {
        case any, morning, afternoon, evening

        private static let noon = PlanClock(hour: 12, minute: .zero)
        private static let dusk = PlanClock(hour: 18, minute: .zero)
        var label: String {
            switch self {
            case .any: "不限"
            case .morning: "上午"
            case .afternoon: "下午"
            case .evening: "晚上"
            }
        }

        private func interval(on date: Date) -> DateInterval? {
            guard let day = PlanPolicy.calendar.dateInterval(of: .day, for: date),
                  let noon = Self.noon.exactDate(on: date), let dusk = Self.dusk.exactDate(on: date),
                  day.start < noon, noon < dusk, dusk < day.end else { return nil }
            switch self {
            case .any: return day
            case .morning: return DateInterval(start: day.start, end: noon)
            case .afternoon: return DateInterval(start: noon, end: dusk)
            case .evening: return DateInterval(start: dusk, end: day.end)
            }
        }

        func contains(_ slot: DateInterval) -> Bool {
            guard self != .any, let span = interval(on: slot.start) else { return false }
            return span.start <= slot.start && slot.end <= span.end
        }

        func preferredDays(_ days: [GanttSlotPlan.Day]) throws -> [GanttSlotPlan.Day] {
            guard self != .any else { return [] }
            return try days.compactMap { day in
                try Task.checkCancellation()
                guard let first = day.gaps.first, let span = interval(on: first.start) else { return nil }
                let gaps = day.gaps.compactMap { gap -> DateInterval? in
                    let start = max(span.start, gap.start), end = min(span.end, gap.end)
                    return start < end ? DateInterval(start: start, end: end) : nil
                }
                return gaps.isEmpty ? nil : GanttSlotPlan.Day(gaps: gaps, availableMinutes: day.availableMinutes)
            }
        }
    }

    static let unsplittable = Problem("仅填写估时的本机和 Markdown 任务可分段。")
    static let invalidMinimum = Problem("单次最短时长无效。")
    var mode: Mode = .automatic
    var period: Period = .any
    var minimumMinutes: Int?

    func validate() throws {
        if let minimumMinutes, !PlanCapacitySettings.blockChoices.contains(minimumMinutes) {
            throw Self.invalidMinimum
        }
    }
}

/// One explicit local opt-in per workspace, work scope and project. Neither
/// names, paths nor task/calendar content are written to the defaults domain.
struct SmartSlotPreference {
    private enum Policy {
        static let prefix = "planner.smartSlots.v1."
        static let byteLimit = 512
    }
    private struct Scope: Encodable {
        let home: String
        let project: String
        let work: PlanWorkScope
    }
    let key: String

    init?(project: PlanFacet?, home: URL, work: PlanWorkScope) {
        guard home.isFileURL, let project, (try? project.validate()) != nil else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let scope = Scope(home: home.standardizedFileURL.path, project: project.id, work: work)
        guard let data = try? encoder.encode(scope) else { return nil }
        key = Policy.prefix + Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func read(defaults: UserDefaults = .standard) -> SmartSlotOptions? {
        guard let data = defaults.data(forKey: key), data.count <= Policy.byteLimit,
              let options = try? JSONDecoder().decode(SmartSlotOptions.self, from: data),
              (try? options.validate()) != nil else { return nil }
        return options
    }

    func save(_ options: SmartSlotOptions?, defaults: UserDefaults = .standard) {
        guard let options else {
            defaults.removeObject(forKey: key)
            return
        }
        guard (try? options.validate()) != nil, let data = try? JSONEncoder().encode(options),
              data.count <= Policy.byteLimit else { return }
        defaults.set(data, forKey: key)
    }
}
