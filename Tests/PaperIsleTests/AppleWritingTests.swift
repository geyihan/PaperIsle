import AppKit
import SwiftUI
import IsleCore
import Testing
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import PaperIsle

@MainActor
@Suite("Apple 智能扩展、系统状态与临时草稿")
struct AppleWritingTests {
    private enum Fixture {
        static let initial = "下周五整理试读反馈。"
        static let changed = "下周五汇总试读反馈。"
        static let old = #"{"enabled":["omniFocus"],"refresh":5,"background":true}"#
        static let damaged = [
            #"{"enabled":["appleIntelligence","appleIntelligence"],"refresh":0}"#,
            #"{"enabled":["appleIntelligence","unknown"],"refresh":0}"#,
            #"{"enabled":["appleIntelligence"],"refresh":5}"#,
            #"{"enabled":["appleIntelligence"],"refresh":0,"background":true}"#,
            #"{"enabled":["appleIntelligence"],"refresh":0,"background":null}"#
        ]
    }

    @Test("新安装、旧配置、破损配置和独立视图均不擅自启用")
    func defaultOff() throws {
        #expect(!EnvironmentValues().appleWritingEnabled)
        #expect(!ExtensionPreferences().enabled.contains(.appleIntelligence))
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(ExtensionPreferences.self, from: Data(Fixture.old.utf8))
        #expect(legacy.enabled == [.omniFocus] && legacy.background)
        for invalid in Fixture.damaged {
            let parsed = try decoder.decode(ExtensionPreferences.self, from: Data(invalid.utf8))
            #expect(parsed == ExtensionPreferences())
        }
    }

    @Test("同时启用后开关独立，重启保留选择，Apple 智能无法启动外部读取")
    func independentSwitches() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: Desktop.settings.lastPathComponent)
        var preferences = try JSONDecoder().decode(ExtensionPreferences.self, from: Data(Fixture.old.utf8))
        let original = preferences
        preferences.set(.appleIntelligence, enabled: true)
        #expect(preferences.sameOmniSettings(as: original) && preferences != original)
        try LocalState(extensions: preferences).save(to: file)
        var both = try #require(LocalState.read(from: file).extensions)
        #expect(both == preferences)
        both.set(.appleIntelligence, enabled: false)
        #expect(both == original)
        preferences.set(.omniFocus, enabled: false)
        #expect(preferences.enabled == [.appleIntelligence])
        #expect(!preferences.background && preferences.refresh == .manual)
        #expect(!OmniPlanSync.Trigger.manual.permitted(preferences))
        #expect(!OmniPlanSync.Trigger.automatic.permitted(preferences))
        try LocalState(extensions: preferences).save(to: file)
        #expect(try LocalState.read(from: file).extensions == preferences)
    }

    #if canImport(FoundationModels)
    @Test("系统写作工具和设备端模型单独判定，不可用时不检测语言")
    func independentAvailability() {
        guard #available(macOS 26.0, *) else { return }
        typealias Status = AppleIntelligenceStatus
        func unexpected() -> Bool {
            Issue.record("不可用的模型不应触发语言查询")
            return false
        }
        let rejected = Status.classify(.unavailable(.deviceNotEligible), chinese: unexpected())
        #expect(rejected == .ineligible)
        #expect(Status(tools: .available, model: rejected).tools == .available)
        let disabled = Status.classify(.unavailable(.appleIntelligenceNotEnabled), chinese: unexpected())
        let preparing = Status.classify(.unavailable(.modelNotReady), chinese: unexpected())
        #expect(disabled == .disabled && preparing == .preparing)
        #expect(Status.classify(.available, chinese: false) == .unsupportedLanguage)
        #expect(Status.classify(.available, chinese: true) == .available)
    }
    #endif

    @Test("无效内容不进入编辑器，报告素材与写回上限分别校验")
    func inputAndOutput() throws {
        let full = String(repeating: "书", count: AppleWritingPolicy.maxInput)
        try AppleWritingPolicy.validateInput(full)
        for text in ["", " \t\n ", "原文\u{0}附加", full + "超"] {
            let rejected = AppleWritingSession(text: text)
            #expect(rejected.inputError != nil && rejected.original.isEmpty && rejected.draft.isEmpty)
            #expect(throws: Problem.self) { try AppleWritingPolicy.validateResult(text, context: .markdown) }
        }
        for target: AppleWritingContext in [.dailyReport, .dailySummary, .weekly] {
            #expect(throws: Problem.self) { try AppleWritingPolicy.validateResult(full, context: target) }
            try AppleWritingPolicy.validateResult(String(full.prefix(PlanPolicy.maxNote)), context: target)
        }
        try AppleWritingPolicy.validateResult(full, context: .markdown)
        try AppleWritingPolicy.validateResult(full, context: .reading)
    }

    @Test("粘贴和系统替换拒绝溢出、断开的 UTF-16 选区和过长结果")
    func editBoundary() {
        let text = "准备📚书单"
        let emoji = (text as NSString).range(of: "📚")
        #expect(AppleWritingPolicy.permitsEdit(emoji, in: text, replacement: Fixture.changed))
        for invalid in [NSRange(location: NSNotFound, length: .zero), .init(location: .zero, length: .max),
                        .init(location: emoji.location, length: 1), .init(location: -1, length: .zero)] {
            #expect(!AppleWritingPolicy.permitsEdit(invalid, in: text, replacement: Fixture.changed))
        }
        let large = String(repeating: "📚", count: AppleWritingPolicy.maxInput)
        #expect(!AppleWritingPolicy.permitsEdit(emoji, in: text, replacement: large))
    }

    @Test("写入只使用已确认、稳定的当前草稿，撤销授权与切换内容后拒绝旧结果")
    func guardedDraft() throws {
        let session = AppleWritingSession(text: Fixture.initial)
        let view = NSTextView()
        session.attach(view)
        #expect(try session.result(context: .reading, isCurrent: { true }) == Fixture.initial)
        #expect(throws: Problem.self) { try session.result(context: .markdown, isCurrent: { true }) }
        view.string = Fixture.changed
        session.textViewWritingToolsWillBegin(view)
        #expect(throws: Problem.self) { try session.result(context: .dailySummary, isCurrent: { true }) }
        #expect(throws: Problem.self) { try session.restore() }
        session.textViewWritingToolsDidEnd(view)
        #expect(throws: Problem.self) { try session.present(isCurrent: { false }) }
        #expect(throws: Problem.self) { try session.result(context: .dailyReport, isCurrent: { false }) }
        #expect(try session.result(context: .weekly, isCurrent: { true }) == Fixture.changed)
        #expect(session.original == Fixture.initial)
        try session.restore()
        #expect(view.string == Fixture.initial && session.draft == Fixture.initial)
    }
}
