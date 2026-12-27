import Foundation
import IsleCore
import OSLog

/// Local feature registrations only. A mounted library cannot install code,
/// turn on an extension, or supply an automation target.
enum BuiltInExtension: String, CaseIterable, Identifiable, Codable, Sendable {
    case omniFocus, appleIntelligence
    var id: Self { self }
    var title: String {
        switch self {
        case .omniFocus: "OmniFocus"
        case .appleIntelligence: "Apple 智能"
        }
    }
    var symbol: String {
        switch self {
        case .omniFocus: "checklist"
        case .appleIntelligence: AppleWritingUI.symbol
        }
    }
}

enum OmniRefresh: Int, CaseIterable, Codable, Sendable {
    case manual = 0, five = 5, fifteen = 15, thirty = 30
    private static let secondsPerMinute = 60
    var backgroundCadence: Self { self == .manual ? .fifteen : self }
    var interval: TimeInterval? {
        self == .manual ? nil : TimeInterval(rawValue * Self.secondsPerMinute)
    }
    var title: String { self == .manual ? "手动" : "每 \(rawValue) 分钟" }
    func isDue(lastAttempt: Date?, now: Date) -> Bool {
        guard let interval else { return false }
        guard let lastAttempt else { return true }
        let elapsed = now.timeIntervalSince(lastAttempt)
        return elapsed < .zero || elapsed >= interval
    }
}

struct ExtensionPreferences: Codable, Equatable, Sendable {
    private(set) var enabled: Set<BuiltInExtension> = []
    private(set) var refresh = OmniRefresh.manual
    private(set) var background = false
    // Older settings have no grant identity. Issue one only when the user
    // changes OmniFocus access, never while reading or re-saving a legacy file.
    private var omniGrant: UUID?
    static let unavailable = Problem("OmniFocus 扩展未启用。")
    static let intervalRequired = Problem("后台自动同步需要定时刷新。")
    static let saveFailed = Problem("未能保存扩展设置，已保留原设置。")
    static let changed = Problem("本机 OmniFocus 授权或同步设置已变化。请重新加载工作区后再操作。")

    private struct Settings: Decodable {
        let extensions: ExtensionPreferences?
    }

    /// Compare the grant alone. UI state, library selection and other
    /// extensions may change without withdrawing a pending OmniFocus read.
    func checkOmniSettings(in bytes: Data?) throws {
        let saved: Self
        if let bytes {
            guard !bytes.isEmpty, bytes.count <= Desktop.maxSettings,
                  let settings = try? JSONDecoder().decode(Settings.self, from: bytes) else { throw Self.changed }
            saved = settings.extensions ?? Self()
        } else {
            saved = Self()
        }
        guard sameOmniSettings(as: saved) else {
            Desktop.log.warning("OmniFocus settings changed on disk, operation stopped")
            throw Self.changed
        }
    }

    init() {}

    init(from decoder: Decoder) throws {
        // A damaged optional preference must neither grant access nor prevent
        // the user from opening their existing local libraries.
        guard let fields = try? decoder.container(keyedBy: CodingKeys.self),
              let values = try? fields.decode([BuiltInExtension].self, forKey: .enabled),
              values.count <= BuiltInExtension.allCases.count, Set(values).count == values.count,
              let cadence = try? fields.decode(OmniRefresh.self, forKey: .refresh),
              cadence == .manual || values.contains(.omniFocus) else {
            Desktop.log.warning("Invalid extension preferences, external actions disabled")
            return
        }
        let grant: UUID?
        if fields.contains(.omniGrant) {
            guard values.contains(.omniFocus),
                  let saved = try? fields.decode(UUID.self, forKey: .omniGrant) else {
                Desktop.log.warning("Invalid OmniFocus grant, external actions disabled")
                return
            }
            grant = saved
        } else { grant = nil }
        // Earlier versions granted permission only while the planner was in front.
        // Absence is valid for those archives. Null or a malformed flag is not.
        if fields.contains(.background) {
            guard let consent = try? fields.decode(Bool.self, forKey: .background),
                  !consent || cadence.interval != nil else {
                Desktop.log.warning("Invalid background refresh preference, external actions disabled")
                return
            }
            background = consent
        }
        enabled = Set(values)
        refresh = cadence
        omniGrant = grant
    }

    mutating func set(_ item: BuiltInExtension, enabled active: Bool) {
        if active { enabled.insert(item) }
        else {
            enabled.remove(item)
            switch item {
            case .omniFocus:
                omniGrant = nil
                refresh = .manual
                background = false
            case .appleIntelligence: break
            }
        }
    }

    /// Other extensions can be switched while an OmniFocus read is in flight.
    func sameOmniSettings(as other: Self) -> Bool {
        enabled.contains(.omniFocus) == other.enabled.contains(.omniFocus) &&
            refresh == other.refresh && background == other.background && omniGrant == other.omniGrant
    }

    fileprivate mutating func renewOmniGrant() {
        omniGrant = enabled.contains(.omniFocus) ? UUID() : nil
    }

    mutating func setRefresh(_ interval: OmniRefresh) throws {
        guard interval == .manual || enabled.contains(.omniFocus) else { throw Self.unavailable }
        refresh = interval
        if interval == .manual { background = false }
    }

    mutating func setBackground(_ active: Bool) throws {
        guard !active || enabled.contains(.omniFocus) else { throw Self.unavailable }
        guard !active || refresh.interval != nil else { throw Self.intervalRequired }
        background = active
    }
}

extension Workspace {
    var extensions: ExtensionPreferences { local.extensions ?? ExtensionPreferences() }
    var omniEnabled: Bool { extensions.enabled.contains(.omniFocus) }
    var appleWritingEnabled: Bool { extensions.enabled.contains(.appleIntelligence) }

    func configureExtensions(_ change: (inout ExtensionPreferences) throws -> Void) throws {
        var next = extensions
        try change(&next)
        guard next != extensions else { return }
        let refreshChanged = !extensions.sameOmniSettings(as: next)
        if refreshChanged { next.renewOmniGrant() }
        update { $0.extensions = next }
        guard extensions == next else { throw ExtensionPreferences.saveFailed }
        Desktop.log.info("Extension preferences saved, enabled count \(next.enabled.count, privacy: .public), read interval \(next.refresh.rawValue, privacy: .public), background \(next.background, privacy: .public)")
        if refreshChanged { self.updateOmniRefresh() }
    }
}
