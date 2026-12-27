import Foundation
import Combine
import IsleCore
import OSLog

extension CalendarBusyFeed {
    // Keep CAL-01's local defaults, including previously chosen colors. No
    // calendar access is inferred from a workspace or its OmniFocus grant.
    static let revisionKey = "PaperIsle.planner.calendarRevision"
    static let displayOnlyKey = "PaperIsle.planner.calendarDisplayOnly"
    static let grantKey = "PaperIsle.planner.calendarGrant"
    private static let settingsLock = NSRecursiveLock()

    struct Settings: Equatable, Sendable {
        let enabled: Bool
        let selection: [String: String]
        let displayOnly: Set<String>
        let revision: UUID?
        let grant: UUID?

        static func valid(_ id: String) -> Bool {
            id.utf8.count <= MeetingPolicy.identifierLimit && !id.clean.isEmpty &&
                id.rangeOfCharacter(from: .controlCharacters) == nil
        }

        init(_ defaults: UserDefaults) {
            let value = defaults.object(forKey: preference) as? NSNumber
            let requested = value.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
            let stamp = defaults.object(forKey: revisionKey)
            revision = (stamp as? String).flatMap(UUID.init(uuidString:))
            let session = defaults.object(forKey: grantKey)
            grant = (session as? String).flatMap(UUID.init(uuidString:))
            let saved = defaults.dictionary(forKey: selectionKey) as? [String: String] ?? [:]
            let valid = saved.count <= MeetingPolicy.maxCalendars
                ? saved.filter { Self.valid($0.key) && PlaceRGB($0.value) != nil } : [:]
            // Older configurations counted every selected calendar. A corrupt
            // exception list must never silently turn display-only time into work.
            if let raw = defaults.object(forKey: displayOnlyKey) {
                guard let ids = raw as? [String], ids.count <= MeetingPolicy.maxCalendars,
                      ids.allSatisfy({ Self.valid($0) && valid[$0] != nil }),
                      Set(ids).count == ids.count else {
                    enabled = false
                    displayOnly = []
                    selection = [:]
                    return
                }
                displayOnly = Set(ids)
            } else { displayOnly = [] }
            enabled = requested && (stamp == nil || revision != nil) && (session == nil || grant != nil)
            selection = valid
        }
    }

    static func settings(in defaults: UserDefaults = .standard) -> Settings {
        settingsLock.withLock { Settings(defaults) }
    }

    static var revision: UUID? { settings().revision }

    @MainActor static func apply(_ selection: [String: String]?, displayOnly: Set<String>? = nil,
                                 replacing expected: Settings,
                                 in defaults: UserDefaults) throws -> Settings {
        try settingsLock.withLock {
            guard Settings(defaults) == expected else { throw CalendarIntegration.UI.changed }
            if let selection {
                let exceptions = displayOnly ?? expected.displayOnly.intersection(selection.keys)
                guard !selection.isEmpty, selection.count <= MeetingPolicy.maxCalendars,
                      exceptions.isSubset(of: selection.keys),
                      selection.allSatisfy({ Settings.valid($0.key) && PlaceRGB($0.value) != nil })
                else { throw CalendarIntegration.UI.required }
                defaults.set(selection, forKey: selectionKey)
                defaults.set(exceptions.sorted(), forKey: displayOnlyKey)
            } else {
                defaults.set(false, forKey: preference)
            }
            // Read settings can change during the same grant. Cycling the
            // extension must retire every write consent from the prior grant.
            if selection == nil || !expected.enabled {
                defaults.set(UUID().uuidString, forKey: grantKey)
            }
            defaults.set(UUID().uuidString, forKey: revisionKey)
            if selection != nil { defaults.set(true, forKey: preference) }
            return Settings(defaults)
        }
    }
}

@MainActor
final class CalendarIntegration: ObservableObject {
    typealias Feed = CalendarBusyFeed
    enum UI {
        static let defaultHex = "#3478BD"
        static let denied = Problem("未获得日历读取权限。请在系统设置的「隐私与安全性 → 日历」中允许访问。")
        static let required = Problem("请选择至少一本当前可读取的日历。")
        static let unavailable = Problem("无法获取有效的日历列表。请刷新后重试。")
        static let changed = Problem("日历设置已改变，已保留最新选择。请重新打开日历列表。")
        static let limit = Problem("最多选择 \(MeetingPolicy.maxCalendars) 本日历。已保留原选择，可按账户或搜索结果分批选择。")
        static let removed = "部分已选日历不可用。请核对剩余选择，保存后将移除失效的来源。"
        static let maxSources = 2_048
    }

    @Published private(set) var state: Feed.Settings
    @Published private(set) var choices = [Feed.Source]()
    private(set) var accounts = [CalendarReadAccount]()
    @Published private(set) var selected = [String: String]()
    @Published private(set) var displayOnly = Set<String>()
    @Published private(set) var issue: String?
    @Published private(set) var authorized: Bool
    @Published private(set) var editing = false
    @Published private(set) var asking = false
    private let defaults: UserDefaults
    private let readable: () -> Bool
    private let request: () async throws -> Bool
    private let sources: @MainActor () -> [Feed.Source]
    private let notifications: NotificationCenter
    private var active: UUID?
    // Clearing a checkbox and selecting it again within one edit keeps its draft style.
    private var unchecked = [String: (hex: String, displayOnly: Bool)]()

    init(defaults: UserDefaults = .standard, readable: @escaping () -> Bool = { Feed.readable },
         request: @escaping () async throws -> Bool = { try await Feed.requestAccess() },
         sources: @escaping @MainActor () -> [Feed.Source] = { Feed.sources() },
         notifications: NotificationCenter = .default) {
        self.defaults = defaults
        self.readable = readable
        self.request = request
        self.sources = sources
        self.notifications = notifications
        let saved = Feed.settings(in: defaults)
        state = saved
        authorized = saved.enabled && readable()
    }

    func reload() {
        let saved = Feed.settings(in: defaults)
        let allowed = (saved.enabled || editing || asking || issue == UI.denied.message) && readable()
        if authorized != allowed { authorized = allowed }
        if allowed && issue == UI.denied.message { issue = nil }
        if saved != state {
            let stale = editing || asking
            cancel()
            state = saved
            if stale { issue = UI.changed.message }
        } else if editing && !allowed {
            cancel()
            issue = UI.denied.message
        }
    }

    private func directory() throws -> (list: [Feed.Source], accounts: [CalendarReadAccount]) {
        guard readable() else { throw UI.denied }
        let list = sources()
        guard readable() else { throw UI.denied }
        func validLabel(_ label: String) -> Bool {
            label.utf8.count <= MeetingPolicy.fieldLimit * MemoryLayout<Unicode.Scalar>.size &&
                !label.clean.isEmpty && label.count <= MeetingPolicy.fieldLimit &&
                label.rangeOfCharacter(from: .controlCharacters) == nil
        }
        guard !list.isEmpty, list.count <= UI.maxSources,
              list.allSatisfy({ Feed.Settings.valid($0.id) && validLabel($0.label) &&
                  ($0.accountID.map(Feed.Settings.valid) ?? true) &&
                  ($0.account.map(validLabel) ?? true) && ($0.title.map(validLabel) ?? true) }),
              Set(list.map(\.id)).count == list.count else { throw UI.unavailable }
        return (list, try CalendarReadAccount.groups(list))
    }

    /// Only an explicit enable or edit action can request system access.
    /// A delayed system response cannot revive a cancelled editor.
    func begin() async {
        guard !asking, !Task.isCancelled else { return }
        guard state == Feed.settings(in: defaults) else { fail(UI.changed); return }
        let ticket = UUID()
        active = ticket
        asking = true
        issue = nil
        defer { if active == ticket { asking = false; active = nil } }
        do {
            if !readable() {
                let granted = try await request()
                guard active == ticket, !Task.isCancelled else { return }
                guard granted else { throw UI.denied }
            }
            guard state == Feed.settings(in: defaults) else { throw UI.changed }
            let (list, grouped) = try directory()
            guard active == ticket, !Task.isCancelled else { return }
            authorized = true
            let ids = Set(list.map(\.id))
            if !editing && !state.enabled && !state.selection.isEmpty && state.selection.keys.allSatisfy(ids.contains) {
                try publish(state.selection)
                return
            }
            let previous = editing ? selected : state.selection
            selected = previous.filter { ids.contains($0.key) }
            displayOnly = (editing ? displayOnly : state.displayOnly).intersection(selected.keys)
            unchecked = unchecked.filter { ids.contains($0.key) }
            if previous.count != selected.count { issue = UI.removed }
            accounts = grouped
            choices = list
            editing = true
        } catch {
            guard active == ticket, !Task.isCancelled else { return }
            fail(error)
        }
    }

    func choose(_ id: String, enabled: Bool) {
        choose([id], enabled: enabled)
    }

    private func batch(_ ids: [String]) -> [Feed.Source]? {
        guard editing, !asking, !ids.isEmpty, ids.count <= choices.count,
              ids.allSatisfy(Feed.Settings.valid) else { issue = UI.unavailable.message; return nil }
        let keys = Set(ids)
        let batch = choices.filter { keys.contains($0.id) }
        guard batch.count == ids.count else { issue = UI.unavailable.message; return nil }
        return batch
    }

    // Validate the entire group first. A partial "select all" would silently
    // drop sources and leave the displayed availability incorrect.
    func choose(_ ids: [String], enabled: Bool) {
        guard let sources = batch(ids) else { return }
        guard !enabled || Set(selected.keys).union(ids).count <= MeetingPolicy.maxCalendars else {
            issue = UI.limit.message
            return
        }
        var colors = selected, exceptions = displayOnly
        for source in sources {
            let id = source.id
            if enabled {
                guard colors[id] == nil else { continue }
                let previous = unchecked.removeValue(forKey: id)
                colors[id] = previous?.hex ?? state.selection[id] ?? source.color?.hex ?? UI.defaultHex
                if previous?.displayOnly ?? state.displayOnly.contains(id) { exceptions.insert(id) }
            } else if let hex = colors.removeValue(forKey: id) {
                unchecked[id] = (hex, exceptions.remove(id) != nil)
            }
        }
        selected = colors
        displayOnly = exceptions
        issue = nil
    }

    func setBusy(_ id: String, enabled: Bool) {
        guard editing, !asking, Feed.Settings.valid(id), selected[id] != nil else {
            issue = UI.unavailable.message
            return
        }
        if enabled { displayOnly.remove(id) }
        else { displayOnly.insert(id) }
        issue = nil
    }

    func resetColors(_ ids: [String]) {
        guard let sources = batch(ids) else { return }
        var colors = selected
        for source in sources where colors[source.id] != nil {
            colors[source.id] = source.color?.hex ?? UI.defaultHex
        }
        selected = colors
        issue = nil
    }

    func color(_ id: String, hex: String) {
        guard editing, !asking, Feed.Settings.valid(id), selected[id] != nil, let color = PlaceRGB(hex) else {
            issue = UI.unavailable.message
            return
        }
        selected[id] = color.hex
        issue = nil
    }

    func save() {
        guard editing, !asking else { return }
        do {
            guard !selected.isEmpty else { throw UI.required }
            let available = Set(try directory().list.map(\.id))
            guard selected.keys.allSatisfy(available.contains) else { throw UI.unavailable }
            try publish(selected)
        } catch { fail(error) }
    }

    func disable() {
        cancel()
        let saved = Feed.settings(in: defaults)
        state = saved
        guard saved.enabled else { return }
        do { try publish(nil) }
        catch { fail(error) }
    }

    func cancel() {
        active = nil
        asking = false
        editing = false
        selected = [:]
        displayOnly = []
        unchecked = [:]
        accounts = []
        choices = []
        issue = nil
    }

    private func publish(_ colors: [String: String]?) throws {
        if colors != nil && !readable() { throw UI.denied }
        let saved = try Feed.apply(colors, displayOnly: editing ? displayOnly : nil,
                                   replacing: state, in: defaults)
        cancel()
        state = saved
        authorized = saved.enabled
        PlanArchivePolicy.log.info("Calendar access updated, enabled \(saved.enabled, privacy: .public), selected \(saved.selection.count, privacy: .public), displayOnly \(saved.displayOnly.count, privacy: .public)")
        notifications.post(name: Feed.refresh, object: nil)
    }

    private func fail(_ error: Error) {
        reload()
        issue = (error as? Problem)?.message ?? UI.unavailable.message
        PlanArchivePolicy.log.warning("Calendar configuration rejected")
    }
}
