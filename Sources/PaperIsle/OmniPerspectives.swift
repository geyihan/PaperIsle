import Foundation
import IsleCore
import OSLog

enum OmniPerspectivePolicy: LocalArchivePolicy {
    static let file = "omni-perspectives.json"
    static let schema = 1
    static let maxBytes = Policy.maxRecord
    static let limit = PlanPolicy.maxPreferences
    static let unavailable = Problem("无法读写本机透视偏好。已保留原文件。")
    static let stale = Problem("透视偏好已有变化，请重新打开列表。")
    static let unsupported = Problem("缺少可用的自定义透视目录，请先完整刷新 OmniFocus。")
    static let failed = Problem("无法核实切换结果。请检查 OmniFocus 窗口、透视和自动化权限。")
    static let full = Problem("本机最多收藏或隐藏各 \(limit) 个透视。")
    static let timeout = Duration.seconds(10)
    static let activationTimeout = Duration.seconds(1)
    static let activationInterval = Duration.milliseconds(40)
    static let responseBytes = 1024
    static let log = Logger(subsystem: Policy.subsystem, category: "omni-perspectives")

    static func valid(_ id: String) -> Bool {
        TaskLinkPolicy.validID(id) && !TaskLinkPolicy.isOccurrenceID(id)
    }
}

/// Preferences contain only the ordered IDs. Missing and renamed perspectives
/// never inherit another object's position merely because their labels match.
struct OmniPerspectiveDirectory: Sendable {
    typealias Row = OmniCatalog.Perspective
    private typealias Rule = OmniPerspectivePolicy
    enum Change { case pin, unpin, earlier, later, hide, show }

    private struct Preferences: Codable, Sendable {
        var schema = Rule.schema
        var pins: [String] = []
        var hidden: [String] = []

        func validate() throws {
            guard schema == Rule.schema, pins.count <= Rule.limit, hidden.count <= Rule.limit,
                  (pins + hidden).allSatisfy(Rule.valid),
                  Set(pins + hidden).count == pins.count + hidden.count else { throw Rule.unavailable }
        }
    }

    private let home: URL
    private let entries: [Row]
    private let byID: [String: Row]
    private let duplicateNames: Set<String>
    private var options = Preferences()
    private(set) var revision = UUID()
    private(set) var pinPositions = [String: Int]()
    private var baseline: Data?
    private(set) var issue: String?
    var pins: [String] { options.pins }
    var hiddenCount: Int { options.hidden.count }
    var count: Int { entries.count }

    init(catalog: OmniCatalog?, home: URL) throws {
        guard let catalog, catalog.capabilities?.supports(.perspectives) == true,
              let rows = catalog.perspectives, rows.count <= OmniCatalog.maxPerspectives else { throw Rule.unsupported }
        var index = [String: Row](), names = Set<String>(), duplicates = Set<String>()
        for row in rows {
            try Task.checkCancellation()
            try PlanPolicy.check(row.name, "透视名称", limit: PlanPolicy.maxFacet)
            guard Rule.valid(row.id), index.updateValue(row, forKey: row.id) == nil else { throw Rule.unsupported }
            if !names.insert(row.name).inserted { duplicates.insert(row.name) }
        }
        self.home = home
        entries = rows
        byID = index
        duplicateNames = duplicates
        do {
            guard let bytes = try LocalArchiveFile<Rule>(home: home).read() else { return }
            var loaded = try JSONDecoder().decode(Preferences.self, from: bytes)
            try loaded.validate()
            loaded.pins.removeAll { index[$0] == nil }
            loaded.hidden.removeAll { index[$0] == nil }
            baseline = bytes
            install(loaded)
        } catch {
            issue = Rule.unavailable.message
            Rule.log.warning("Perspective preferences unavailable, preserving original")
        }
    }

    private mutating func install(_ next: Preferences) {
        options = next
        pinPositions.removeAll(keepingCapacity: true)
        for index in next.pins.indices { pinPositions[next.pins[index]] = index }
        revision = UUID()
    }

    func duplicate(_ row: Row) -> Bool { duplicateNames.contains(row.name) }

    func rows(query: String, hidden: Bool) -> [Row] {
        guard query.utf8.count <= Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size,
              query.count <= Policy.maxQuery else { return [] }
        let search = query.clean
        let suppressed = Set(options.hidden)
        let list = hidden ? entries.filter { suppressed.contains($0.id) } :
            options.pins.compactMap { byID[$0] } + entries.filter { !suppressed.contains($0.id) && pinPositions[$0.id] == nil }
        guard !search.isEmpty else { return list }
        var matches = [Row]()
        for row in list {
            guard !Task.isCancelled else { return [] }
            if row.name.localizedStandardContains(search) || row.id.contains(search) { matches.append(row) }
        }
        return matches
    }

    mutating func update(_ row: Row, _ change: Change) throws {
        guard issue == nil, byID[row.id] == row else { throw Rule.stale }
        var next = options
        let pin = next.pins.firstIndex(of: row.id)
        let hidden = next.hidden.contains(row.id)
        switch change {
        case .pin:
            guard pin == nil, !hidden else { throw Rule.stale }
            guard next.pins.count < Rule.limit else { throw Rule.full }
            next.pins.append(row.id)
        case .unpin:
            guard let pin else { throw Rule.stale }
            next.pins.remove(at: pin)
        case .earlier, .later:
            guard let pin else { throw Rule.stale }
            let to = change == .earlier ? pin - 1 : pin + 1
            guard next.pins.indices.contains(to) else { throw Rule.stale }
            next.pins.swapAt(pin, to)
        case .hide:
            guard !hidden else { throw Rule.stale }
            guard next.hidden.count < Rule.limit else { throw Rule.full }
            if let pin { next.pins.remove(at: pin) }
            next.hidden.append(row.id)
        case .show:
            guard hidden else { throw Rule.stale }
            next.hidden.removeAll { $0 == row.id }
        }
        try next.validate()
        let bytes = try JSONEncoder().encode(next)
        try LocalArchiveFile<Rule>(home: home).publish(bytes, replacing: baseline)
        install(next)
        baseline = bytes
        Rule.log.info("Local perspective preferences updated")
    }
}

/// Fixed automation program. The selected ID travels only through stdin.
/// Host filters remain in the host. Only the active perspective ID returns.
enum OmniPerspectiveBridge {
    private typealias Rule = OmniPerspectivePolicy
    static let expression = #"""
    function (id) {
        const failed = () => JSON.stringify({opened:false})
        try {
            if (typeof id !== "string" || !id.length || id.length > \#(TaskLinkPolicy.maxID) ||
                /[^A-Za-z0-9_-]/.test(id)) return failed()
            const view = Perspective.Custom.byIdentifier(id)
            if (!view || view.identifier !== id) return failed()
            const win = document.windows[0]
            if (!win) return failed()
            win.perspective = view
            const active = win.perspective
            if (!active || active.identifier !== id) return failed()
            return JSON.stringify({opened:active.identifier})
        } catch (_) { return failed() }
    }
    """#
    static let transport: OmniTaskWriter.Transport = { bytes in
        try OmniFocusScript.run(bytes, source: OmniTaskWriteScript.program(expression),
                                timeout: Rule.timeout, outputLimit: Rule.responseBytes)
    }

    private struct Receipt: Encodable { let opened: String }

    @MainActor static func open(_ row: OmniCatalog.Perspective, catalog: OmniCatalog?,
                                permit: OmniAutomation.Permit, verify: () throws -> Void,
                                send: @escaping OmniTaskWriter.Transport = transport) async throws {
        try Task.checkCancellation()
        guard permit.current, Rule.valid(row.id), let catalog, catalog.capabilities?.supports(.perspectives) == true,
              let views = catalog.perspectives, views.count <= OmniCatalog.maxPerspectives,
              views.filter({ $0.id == row.id }) == [row] else { throw Rule.unsupported }
        try verify()
        let input = try JSONEncoder().encode(row.id)
        Rule.log.info("Opening selected perspective")
        let data = try await permit.scoped {
            try await OmniAutomation.perform { try send(input) }
        }
        try Task.checkCancellation()
        try verify()
        // The fixed host script returns exactly one ASCII identifier. Reject
        // extra or duplicate fields, ambiguous booleans and mismatched IDs.
        guard permit.current, data.count <= Rule.responseBytes,
              let response = String(data: data, encoding: .utf8),
              Data(response.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
                  == (try JSONEncoder().encode(Receipt(opened: row.id))) else { throw Rule.failed }
        Rule.log.info("Perspective switch verified")
    }
}
