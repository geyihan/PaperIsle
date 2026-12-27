import Foundation
import Testing
@testable import PaperIsle

enum WindowFixture {
    // Exercise the production JXA wrapper without launching an application.
    static func run(_ expression: String, windows: String, input: Data = Data("true".utf8),
                    setup: String = "") throws -> Data {
        let fake = #"""
        function Stub() {
            return {defaultDocument:{id:()=>'test'}, evaluateJavascript: program => {
                const Task = class Task {}
                const Project = class Project {}
                const Folder = class Folder {}
                const Perspective = {Custom:{byIdentifier:id=>id==='p'?{identifier:id}:null}}
                const document = {windows:\#(windows)}
                \#(setup)
                return Function('document','Task','Project','Folder','Perspective','return '+program)(document,Task,Project,Folder,Perspective)
            }}
        }
        """#
        let script = fake + "\n" + OmniTaskWriteScript.program(expression)
            .replacingOccurrences(of: "Application(", with: "Stub(")
        guard !script.contains("Application(") else { throw PlanPolicy.invalid }
        return try OmniFocusScript.run(input, source: script)
    }
}

struct WindowAccessTests {
    @Test func windowProbeChecksAvailabilityWithoutReadingTaskText() throws {
        for windows in ["[]", "[{},{}]", "[{}]", "[{content:{rootNode:{}},focus:null,selection:{folders:[]}}]"] {
            let data = try WindowFixture.run(OmniWindowPolicy.probe, windows: windows)
            let result = try JSONDecoder().decode(OmniCapabilities.self, from: data)
            #expect(result.supports(.window) == (windows == "[{}]" || windows.contains("rootNode")))
            for feature in [OmniCapabilities.Feature.windowFocus, .contentTree, .folderSelection] {
                #expect(result.supports(feature) == windows.contains("rootNode"))
            }
        }
    }

    @MainActor @Test func firstFocusUsesReadOnlyProbeThenGuardedProgram() async throws {
        let access = OmniWindowAccess(), version = UUID(), permit = OmniAutomation.Permit()
        let host = OmniWindowAccess.Host(url: URL(filePath: "/test.app"), pid: 1, build: "10")
        var sent = [OmniWindowCommand]()
        func run(_ authorization: OmniAutomation.Permit) async throws {
            _ = try await access.execute(.windowFocus, input: Data(), host: host, version: version, permit: authorization) { command, _ in
                sent.append(command)
                if command == .probe {
                    #expect(!command.source.contains("documentWindows()"))
                    return try WindowFixture.run(OmniWindowPolicy.probe, windows: "[{focus:null}]")
                }
                #expect(command.source == OmniWindowFocus.program)
                return Data()
            }
        }
        try await run(permit)
        try await run(permit)
        try await run(OmniAutomation.Permit())
        permit.invalidate()
        await #expect(throws: (any Error).self) { try await run(permit) }
        #expect(sent == [.probe, .windowFocus, .windowFocus, .probe, .windowFocus])
    }

    @Test func cacheIsBoundToProcessRevisionAndRevocation() {
        let url = URL(filePath: "/example.app")
        let host = OmniWindowAccess.Host(url: url, pid: 1, build: "42")
        let revision = UUID(), permit = OmniAutomation.Permit()
        let observation = OmniWindowAccess.Observation(host: host, version: revision, permit: permit,
                                                      capabilities: .init(window: true))
        #expect(observation.matches(host, revision))
        #expect(!observation.matches(host, UUID()))
        #expect(!observation.matches(.init(url: url, pid: 1, build: "43"), revision))
        #expect(!observation.matches(.init(url: url, pid: 2, build: "42"), revision))
        #expect(!observation.matches(host, revision, now: observation.observed + OmniWindowPolicy.lifetime))
        permit.invalidate()
        #expect(!observation.matches(host, revision))
    }

    @MainActor @Test func diskRevocationBeforeCompanionAction() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        var local = LocalState(examples: false)
        var prefs = ExtensionPreferences()
        prefs.set(.omniFocus, enabled: true)
        local.extensions = prefs
        try local.save(to: files.settings)
        let model = Workspace(files: files)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        model.launch()
        let timeout = ContinuousClock.now + .seconds(10)
        while model.inProgress || !model.companionEnabled {
            try #require(ContinuousClock.now < timeout)
            try await Task.sleep(for: .milliseconds(10))
        }
        let stamp = MaterialReviewStamp(model, customer: nil)
        try stamp.checkAccess(files)
        local.extensions = .init()
        try local.save(to: files.settings)
        #expect(throws: (any Error).self) { try stamp.checkAccess(files) }
    }
}
