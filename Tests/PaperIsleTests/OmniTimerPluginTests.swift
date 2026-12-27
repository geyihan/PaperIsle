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
        let plugin = try OmniActionPlugin.manifest(info)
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
        var bad = try #require(info[OmniActionPlugin.key] as? [String: String])
        bad["file"] = "../" + plugin.file
        #expect(throws: (any Error).self) { try OmniActionPlugin.manifest([OmniActionPlugin.key: bad]) }
        #expect(throws: (any Error).self) { try OmniActionPlugin.validateHost(nil) }
        #expect(throws: (any Error).self) { try OmniActionPlugin.validateHost(directory) }
    }

    @Test func rejectsMalformedIdentityAndWrongHostVersion() throws {
        let info = try metadata()
        let plugin = try #require(info[OmniActionPlugin.key] as? [String: String])
        for (field, invalid) in [("identifier", "   "), ("sha256", "changed"), ("version", "1..0")] {
            var candidate = plugin
            candidate[field] = invalid
            #expect(throws: (any Error).self) { try OmniActionPlugin.manifest([OmniActionPlugin.key: candidate]) }
        }
        for supported in ["4.0", "4.10.3"] { #expect(OmniActionPlugin.supportsHost(supported)) }
        for bad in ["", ".4.0", "4..0", "4.", "4.1.2x", "3.15", "5.0"] { #expect(!OmniActionPlugin.supportsHost(bad)) }
    }

    @Test func checksResourceIdentityLinksAndLimitsBeforeDispatch() throws {
        let info = try metadata()
        var fields = try #require(info[OmniActionPlugin.key] as? [String: String])
        let source = root.appending(path: "Resources")
        let plugin = try OmniActionPlugin.manifest(info)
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
        let mismatch = try OmniActionPlugin.manifest([OmniActionPlugin.key: fields])
        #expect(throws: (any Error).self) { try mismatch.verifiedURL(in: dir) }
        try FileManager.default.linkItem(at: path, to: temp.appending(path: "other"))
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: dir) }
        try Data(repeating: 0, count: OmniActionPlugin.maximumBytes + 1).write(to: path, options: .atomic)
        #expect(throws: (any Error).self) { try plugin.verifiedURL(in: dir) }
    }

    @Test func leavingSettingsCancelsPendingDispatch() async throws {
        let plugin = try OmniActionPlugin.manifest(metadata())
        let dir = root.appending(path: "Resources")
        var requests = 0
        let installer = OmniActionInstaller(plugin: plugin, resources: dir, host: {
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
        let plugin = try OmniActionPlugin.manifest(metadata())
        let dir = root.appending(path: "Resources")
        let expected = try plugin.verifiedURL(in: dir)
        var calls = 0
        var retry: (() async -> Void)?
        let installer = OmniActionInstaller(plugin: plugin, resources: dir, host: { root }) { url, application in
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

    @Test func companionIsBoundToItsOwnResourceAndOnlyForwardsOnRequest() async throws {
        let info = try metadata()
        let timer = try OmniActionPlugin.manifest(info)
        let companion = try OmniActionPlugin.manifest(info, for: .companion)
        let directory = root.appending(path: "Resources")
        let expected = try companion.verifiedURL(in: directory)
        #expect(timer.file != companion.file && timer.identifier != companion.identifier)
        #expect(PreferencesPage.matching("伴侣") == [.omniFocus])
        var swapped = info
        swapped[OmniActionKind.companion.rawValue] = info[OmniActionKind.timer.rawValue]
        #expect(throws: (any Error).self) { try OmniActionPlugin.manifest(swapped, for: .companion) }
        let wrong = OmniActionInstaller(kind: .companion, plugin: timer, resources: directory, host: {
            Issue.record("插件不匹配时不能访问宿主")
            return root
        }) { _, _ in Issue.record("不能交接错误的动作") }
        await wrong.begin()
        #expect(wrong.state == .failed(OmniActionPlugin.invalid.message))
        var calls = 0
        let installer = OmniActionInstaller(kind: .companion, plugin: companion, resources: directory, host: { root }) {
            file, application in
            calls += 1
            #expect(file == expected && application == root)
        }
        #expect(installer.state == .ready && calls == 0)
        await installer.begin()
        #expect(installer.state == .forwarded && calls == 1)
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let path = temp.appending(component: companion.file)
        try FileManager.default.copyItem(at: expected, to: path)
        let replaced = OmniActionInstaller(kind: .companion, plugin: companion, resources: temp, host: {
            try Data("modified".utf8).write(to: path, options: .atomic)
            return root
        }) { _, _ in Issue.record("校验宿主期间替换的资源不能交接") }
        await replaced.begin()
        #expect(replaced.state == .failed(OmniActionPlugin.invalid.message))
    }

    @Test func cancellingBothActionsDoesNotDispatchOrChangeAuthorization() async throws {
        let info = try metadata()
        func installer(_ kind: OmniActionKind) throws -> OmniActionInstaller {
            let plugin = try OmniActionPlugin.manifest(info, for: kind)
            return OmniActionInstaller(kind: kind, plugin: plugin, resources: root.appending(path: "Resources"),
                host: { Issue.record("取消后不能访问宿主"); return root },
                handoff: { _, _ in Issue.record("取消后不能交接") })
        }
        let preferences = try PreferencesWindow(timer: installer(.timer), companion: installer(.companion))
        preferences.timer.start()
        preferences.companion.start()
        preferences.cancelPluginRequests()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while preferences.timer.state != .cancelled || preferences.companion.state != .cancelled {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        #expect(preferences.window == nil)
    }

    @Test func failureAndCancellationAreNotSuccess() async throws {
        let plugin = try OmniActionPlugin.manifest(metadata())
        let dir = root.appending(path: "Resources")
        let absent = OmniActionInstaller(plugin: plugin, resources: dir, host: { throw OmniActionPlugin.unavailable }) { _, _ in
            Issue.record("未找到应用时不应交接")
        }
        await absent.begin()
        #expect(absent.state == .failed(OmniActionPlugin.unavailable.message))
        let cancelled = OmniActionInstaller(plugin: plugin, resources: dir, host: { root }) { _, _ in
            throw CocoaError(.userCancelled)
        }
        await cancelled.begin()
        #expect(cancelled.state == .cancelled)
        let failed = OmniActionInstaller(plugin: plugin, resources: dir, host: { root }) { _, _ in
            throw NSError(domain: "private", code: 1, userInfo: [NSLocalizedDescriptionKey: root.path])
        }
        await failed.begin()
        #expect(failed.state == .failed(OmniActionPlugin.failed.message))
    }
}
