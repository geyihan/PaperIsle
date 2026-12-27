import Foundation
import Testing
@testable import PaperIsle

@MainActor
@Suite("启动外观", .serialized)
struct LaunchAppearanceTests {
    private enum Sample {
        static let timeout = Duration.seconds(10)
        static let interval = Duration.milliseconds(5)
        static let directoryMode = 0o700
        static let malformed = Data("{".utf8)
        static let padding = UInt8(ascii: " ")
    }

    @Test("无设置文件时使用首次启动外观且不写入设置")
    func firstRunWithoutSettings() throws {
        try withTemporaryWorkspace { files in
            let model = Workspace(files: files)
            #expect(model.appearance == MistAppearance.firstRun)
            #expect(!FileManager.default.fileExists(atPath: files.settings.path))
        }
    }

    @Test("已保存的外观组合在冷启动首帧完全还原且不改写设置文件")
    func restoresSavedAppearanceCombinations() throws {
        for style in PaperStyle.allCases {
            for tone in MistAppearance.Tone.allCases {
                try withTemporaryWorkspace { files in
                    var value = MistAppearance()
                    value.style = style
                    value.tone = tone
                    value.glass = false
                    value.outline = false
                    try LocalState(appearance: value).save(to: files.settings)
                    let before = try Data(contentsOf: files.settings)

                    let model = Workspace(files: files)
                    let after = try Data(contentsOf: files.settings)

                    #expect(model.appearance == value)
                    #expect(after == before)
                }
            }
        }
    }

    @Test("旧版无外观字段的设置回退为默认雾青外观")
    func legacySettingsFallBackToDefaultMist() throws {
        try withTemporaryWorkspace { files in
            try LocalState(serif: true).save(to: files.settings)

            let model = Workspace(files: files)

            #expect(model.appearance == MistAppearance())
            #expect(model.appearance.style == .mist)
            #expect(model.appearance.tone == .system)
        }
    }

    @Test("首帧和完成加载后的外观一致，局部配置不能覆盖原文件", arguments: [false, true])
    func fullLoad(invalidMount: Bool) async throws {
        let files = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: files.home) }
        var appearance = MistAppearance.firstRun
        appearance.tone = .dark
        var state = LocalState(examples: false, serif: true, appearance: appearance)
        if invalidMount { state.mounts = [Mount(id: UUID(), path: "", mode: .editor)] }
        try state.save(to: files.settings)
        let original = try Data(contentsOf: files.settings)
        let model = Workspace(files: files)
        defer { model.markdownMonitor.synchronize([]) }
        #expect(model.appearance == appearance)
        #expect(!model.local.serif && model.local.mounts.isEmpty)
        model.launch()
        model.finishReading()
        #expect(try Data(contentsOf: files.settings) == original)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Sample.timeout)
        while model.inProgress || model.busySearching || model.recognition.busy || model.indexStatus == .working {
            try #require(clock.now < deadline)
            try await Task.sleep(for: Sample.interval)
        }
        #expect(model.appearance == appearance)
        #expect(model.local.mounts.isEmpty)
        #expect((model.errorMessage != nil) == invalidMount)
        #expect(model.local.serif == !invalidMount)
        model.appearance.tone = .light
        if invalidMount {
            #expect(try Data(contentsOf: files.settings) == original)
        } else {
            let saved = try LocalState.read(from: files.settings)
            #expect(saved.appearance?.tone == .light && saved.serif)
        }
    }

    @Test("启动与正常加载都拒绝空文件、损坏数据、超限文件和符号链接")
    func invalidFiles() throws {
        try withTemporaryWorkspace { files in
            let path = files.settings
            func rejected() {
                #expect(throws: (any Error).self) { try LocalState.launchAppearance(from: path) }
                #expect(throws: (any Error).self) { try LocalState.read(from: path) }
            }
            let valid = try JSONEncoder().encode(LocalState(appearance: .firstRun))
            let oversized = valid + Data(repeating: Sample.padding, count: Desktop.maxSettings - valid.count + 1)
            for data in [Data(), Sample.malformed, oversized] {
                try data.write(to: path)
                rejected()
            }
            let target = files.home.appending(path: UUID().uuidString)
            try FileManager.default.removeItem(at: path)
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
            rejected()
            try valid.write(to: target)
            rejected()
        }
    }

    private func withTemporaryWorkspace(_ body: (WorkspaceFiles) throws -> Void) throws {
        let files = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: files.home) }
        try body(files)
    }

    private func makeWorkspace() throws -> WorkspaceFiles {
        let home = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: Sample.directoryMode]
        )
        return WorkspaceFiles(home: home)
    }
}
