import Foundation
import Testing
@testable import PaperIsle

@MainActor
struct OmniTimerPluginTests {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func metadata() throws -> [String: Any] {
        let data = try Data(contentsOf: root.appending(path: "Config/Info.plist"))
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func packagedFileMatchesManifestAndCannotEscape() throws {
        let info = try metadata()
        let plugin = try OmniTimerPlugin.manifest(info)
        let file = try plugin.verifiedURL(in: root.appending(path: "Resources"))
        let script = try String(contentsOf: file, encoding: .utf8)
        #expect(script.contains(plugin.identifier))
        #expect(PreferencesPage.matching("计时") == [.omniFocus])
        #expect(PreferencesPage.matching("写作") == [.appleIntelligence])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = directory.appending(path: plugin.file)
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: directory) }
        try Data("changed".utf8).write(to: fake)
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: directory) }
        try FileManager.default.removeItem(at: fake)
        try FileManager.default.createSymbolicLink(at: fake, withDestinationURL: file)
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: directory) }
        var bad = try #require(info[OmniTimerPlugin.key] as? [String: String])
        bad["file"] = "../" + plugin.file
        #expect(throws: (any Error).self) { try OmniTimerPlugin.manifest([OmniTimerPlugin.key: bad]) }
        #expect(throws: (any Error).self) { try OmniTimerPlugin.validateHost(nil) }
        #expect(throws: (any Error).self) { try OmniTimerPlugin.validateHost(directory) }
    }

    @Test func rejectsMalformedIdentityAndWrongHostVersion() throws {
        let info = try metadata()
        let plugin = try #require(info[OmniTimerPlugin.key] as? [String: String])
        for (field, invalid) in [("identifier", "   "), ("sha256", "changed"), ("version", "1..0")] {
            var candidate = plugin
            candidate[field] = invalid
            #expect(throws: (any Error).self) { try OmniTimerPlugin.manifest([OmniTimerPlugin.key: candidate]) }
        }
        for supported in ["4.0", "4.10.3"] { #expect(OmniTimerPlugin.supportsHost(supported)) }
        for bad in ["", ".4.0", "4..0", "4.", "4.1.2x", "3.15", "5.0"] { #expect(!OmniTimerPlugin.supportsHost(bad)) }
    }

    @Test func checksResourceIdentityLinksAndLimitsBeforeDispatch() throws {
        let info = try metadata()
        var fields = try #require(info[OmniTimerPlugin.key] as? [String: String])
        let source = root.appending(path: "Resources")
        let plugin = try OmniTimerPlugin.manifest(info)
        let original = try plugin.verifiedURL(in: source)
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let dir = temp.appending(path: "copy")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let path = dir.appending(path: plugin.file)
        try FileManager.default.copyItem(at: original, to: path)
        let linked = temp.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: dir)
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: linked) }
        fields["version"] = "99.0"
        let mismatch = try OmniTimerPlugin.manifest([OmniTimerPlugin.key: fields])
        #expect(throws: (any Error).self) { try mismatch.verifiedURL(in: dir) }
        try FileManager.default.linkItem(at: path, to: temp.appending(path: "other"))
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: dir) }
        try Data(repeating: 0, count: OmniTimerPlugin.maximumBytes + 1).write(to: path, options: .atomic)
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: dir) }
    }

    @Test func leavingSettingsCancelsPendingDispatch() async throws {
        let plugin = try OmniTimerPlugin.manifest(metadata())
        let dir = root.appending(path: "Resources")
        var requests = 0
        let installer = OmniTimerInstaller(plugin: plugin, resources: dir, host: {
            requests += 1
            return root
        }) { _, _ in Issue.record("关闭设置后不能交接") }
        installer.start()
        installer.start()
        installer.cancelPending()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while installer.state != .cancelled {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        #expect(requests == 0)
    }

    @Test func explicitHandoffAndDoubleClick() async throws {
        let plugin = try OmniTimerPlugin.manifest(metadata())
        let dir = root.appending(path: "Resources")
        let expected = try plugin.verifiedURL(in: dir)
        var calls = 0
        var retry: (() async -> Void)?
        let installer = OmniTimerInstaller(plugin: plugin, resources: dir, host: { root }) { url, application in
            calls += 1
            #expect(url == expected && application == root)
            await retry?()
        }
        retry = { [weak installer] in await installer?.begin() }
        #expect(calls == 0 && installer.state == .ready)
        await installer.begin()
        #expect(calls == 1 && installer.state == .forwarded)
        retry = nil
    }

    @Test func failureAndCancellationAreNotSuccess() async throws {
        let plugin = try OmniTimerPlugin.manifest(metadata())
        let dir = root.appending(path: "Resources")
        let absent = OmniTimerInstaller(plugin: plugin, resources: dir, host: { throw OmniTimerPlugin.unavailable }) { _, _ in
            Issue.record("未找到应用时不应交接")
        }
        await absent.begin()
        #expect(absent.state == .failed(OmniTimerPlugin.unavailable.message))
        let cancelled = OmniTimerInstaller(plugin: plugin, resources: dir, host: { root }) { _, _ in
            throw CocoaError(.userCancelled)
        }
        await cancelled.begin()
        #expect(cancelled.state == .cancelled)
        let failed = OmniTimerInstaller(plugin: plugin, resources: dir, host: { root }) { _, _ in
            throw NSError(domain: "private", code: 1, userInfo: [NSLocalizedDescriptionKey: root.path])
        }
        await failed.begin()
        #expect(failed.state == .failed(OmniTimerPlugin.failed.message))
    }
}
