import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct OmniPerspectiveTests {
    typealias Directory = OmniPerspectiveDirectory
    private let first = OmniCatalog.Perspective(id: "viewA", name: "同名透视")
    private let second = OmniCatalog.Perspective(id: "viewB", name: "同名透视")
    private let third = OmniCatalog.Perspective(id: "viewC", name: "本周交付")
    private var snapshot: OmniCatalog {
        var value = ActionFixture.catalog([])
        value.capabilities = OmniCapabilities(perspectives: true)
        value.perspectives = [first, second, third]
        return value
    }

    @Test func orderHiddenAndRenamesAreLocalAndIdentityBased() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var directory = try Directory(catalog: snapshot, home: f.home)
        var stale = directory
        try directory.update(second, .pin)
        #expect(throws: Problem.self) { try stale.update(first, .hide) }
        try directory.update(third, .pin)
        try directory.update(third, .earlier)
        #expect(directory.pinPositions == [third.id: 0, second.id: 1])
        #expect(directory.rows(query: "", hidden: false) == [third, second, first])
        #expect(directory.duplicate(second))
        try directory.update(second, .hide)
        #expect(directory.pinPositions == [third.id: 0])
        #expect(directory.rows(query: "同名", hidden: true) == [second])
        #expect(directory.rows(query: "同名", hidden: false) == [first])
        let file = f.home.appending(path: OmniPerspectivePolicy.file)
        let raw = try String(contentsOf: file, encoding: .utf8)
        #expect(!raw.contains(first.name) && !raw.contains(third.name))
        let renamed = OmniCatalog.Perspective(id: third.id, name: "项目")
        var updated = snapshot
        updated.perspectives = [first, renamed]
        let restored = try Directory(catalog: updated, home: f.home)
        #expect(restored.rows(query: "", hidden: false) == [renamed, first])
        #expect(restored.hiddenCount == 0)
        #expect(restored.pinPositions == [third.id: 0])
        #expect(restored.rows(query: "viewC", hidden: false) == [renamed])
    }

    @Test func corruptPreferencesArePreservedAndUnknownCapabilitiesDenied() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var catalog = snapshot
        catalog.capabilities = nil
        #expect(throws: Problem.self) { try Directory(catalog: catalog, home: f.home) }
        catalog = snapshot
        catalog.perspectives = [first, first]
        #expect(throws: Problem.self) { try Directory(catalog: catalog, home: f.home) }
        let file = f.home.appending(path: OmniPerspectivePolicy.file)
        let bytes = Data("{}".utf8)
        try bytes.write(to: file)
        var directory = try Directory(catalog: snapshot, home: f.home)
        #expect(directory.issue != nil)
        #expect(throws: Problem.self) { try directory.update(first, .pin) }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func maximumDirectoryAndSearchBoundaries() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var catalog = snapshot
        let rows = (0..<OmniCatalog.maxPerspectives).map { OmniCatalog.Perspective(id: "P\($0)", name: "透视\($0)") }
        catalog.perspectives = rows
        var directory = try Directory(catalog: catalog, home: f.home)
        let last = try #require(rows.last)
        try directory.update(last, .pin)
        #expect(directory.rows(query: "", hidden: false).first == last)
        #expect(directory.rows(query: last.id, hidden: false) == [last])
        #expect(directory.rows(query: String(repeating: "a", count: Policy.maxQuery + 1), hidden: false).isEmpty)
        catalog.perspectives?.append(first)
        #expect(throws: Problem.self) { try Directory(catalog: catalog, home: f.home) }
    }

    @MainActor @Test func disallowStaleOrOversizeHostReceipt() async throws {
        let permit = OmniAutomation.Permit()
        let row = second
        var reads = 0
        await #expect(throws: Problem.self) {
            try await OmniPerspectiveBridge.open(row, catalog: snapshot, permit: permit, verify: {
                reads += 1
                if reads > 1 { throw PlanArchivePolicy.stale }
            }, send: { data in
                let sent = try? JSONDecoder().decode(String.self, from: data)
                #expect(sent == row.id)
                return Data(#"{"opened":"viewB"}"#.utf8)
            })
        }
        #expect(reads == 2)
        await #expect(throws: Problem.self) {
            try await OmniPerspectiveBridge.open(row, catalog: snapshot, permit: permit, verify: {}, send: { _ in
                Data((#"{"opened":"viewB"}"# + String(repeating: " ", count: OmniPerspectivePolicy.responseBytes)).utf8)
            })
        }
    }

    @MainActor @Test func requireExactPerspectiveReceipt() async throws {
        let permit = OmniAutomation.Permit()
        for malformed in [#"{"opened":true}"#, #"{"opened":"viewA"}"#,
                          #"{"opened":"viewB","failure":"partial"}"#,
                          #"{"opened":"viewB","opened":"viewB"}"#] {
            await #expect(throws: Problem.self) {
                try await OmniPerspectiveBridge.open(second, catalog: snapshot, permit: permit,
                                                      verify: {}, send: { _ in Data(malformed.utf8) })
            }
        }
        try await OmniPerspectiveBridge.open(second, catalog: snapshot, permit: permit,
                                              verify: {}, send: { _ in Data("{\"opened\":\"viewB\"}\n".utf8) })
    }

    private static func simulated(_ setup: String) -> OmniTaskWriter.Transport {
        let fake = #"""
        function Stub() {
            return {defaultDocument:{id:()=>'test'}, evaluateJavascript: program => {
                const document = {windows:[{}]}
                const Perspective = {Custom:{byIdentifier:id=>id === 'viewB' ? {identifier:id} : null}}
                \#(setup)
                return Function('Perspective','document','return '+program)(Perspective,document)
            }}
        }
        """#
        let script = fake + "\n" + OmniTaskWriteScript.program(OmniPerspectiveBridge.expression)
            .replacingOccurrences(of: "Application(", with: "Stub(")
        return { input in
            guard !script.contains("Application(") else { throw PlanPolicy.invalid }
            return try OmniFocusScript.run(input, source: script)
        }
    }

    @MainActor @Test func switchOnlyKnownIDWithPermitAndSuccessfulReadback() async throws {
        let permit = OmniAutomation.Permit()
        var checks = 0
        try await OmniPerspectiveBridge.open(second, catalog: snapshot, permit: permit, verify: { checks += 1 },
                                             send: Self.simulated(""))
        #expect(checks == 2)
        for setup in ["document.windows=[]", "Perspective.Custom.byIdentifier=()=>null",
                      "Object.freeze(document.windows[0])", "Perspective.Custom.byIdentifier=()=>({identifier:'other'})"] {
            await #expect(throws: Problem.self) {
                try await OmniPerspectiveBridge.open(second, catalog: snapshot, permit: permit, verify: {},
                                                     send: Self.simulated(setup))
            }
        }
        permit.invalidate()
        await #expect(throws: Problem.self) {
            try await OmniPerspectiveBridge.open(first, catalog: snapshot, permit: permit, verify: {}, send: { _ in
                Issue.record("撤权后不应发送请求")
                return Data()
            })
        }
    }
}
