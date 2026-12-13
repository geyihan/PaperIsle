import Foundation
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("雾青外观与兼容设置")
struct MistAppearanceTests {
    private func roundTrip(_ original: LocalState, appearance: Any? = nil) throws -> LocalState {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try original.save(to: url)
        if let appearance {
            var values = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            values["appearance"] = appearance
            try JSONSerialization.data(withJSONObject: values).write(to: url)
        }
        return try LocalState.read(from: url)
    }

    @Test("项目显示独立于主题，旧设置或异常值回退自动，保留其他偏好")
    func planProjectDisplay() throws {
        var appearance = MistAppearance.firstRun
        appearance.documentTheme = .cherry
        for mode in PlanProjectDisplay.allCases {
            appearance.projectDisplay = mode
            let loaded = try roundTrip(LocalState(appearance: appearance))
            #expect(loaded.appearance == appearance)
        }
        appearance.projectDisplay = .automatic
        let legacy: [String: Any] = ["documentTheme": "cherry", "style": "plain"]
        #expect(try roundTrip(LocalState(), appearance: legacy).appearance == appearance)
        let invalid: [Any] = ["", "future", -1, ["full"], NSNull(), String(repeating: "x", count: 8192)]
        for value in invalid {
            var fields = legacy
            fields["projectDisplay"] = value
            #expect(try roundTrip(LocalState(), appearance: fields).appearance == appearance)
        }
    }

    @Test("文档主题在本机独立保存，旧版与无效值沿用原有界面风格")
    func documentThemes() throws {
        var original = MistAppearance.firstRun
        original.tone = .dark
        original.outline = false
        for theme in DocumentTheme.allCases {
            var chosen = original
            chosen.documentTheme = theme
            let saved = try roundTrip(LocalState(appearance: chosen, size: .large))
            #expect(saved.appearance == chosen)
            #expect(saved.size == .large)
        }
        let legacy: [String: Any] = ["tone": "dark", "outline": false, "style": "plain"]
        let state = LocalState(serif: true)
        #expect(try roundTrip(state, appearance: legacy).appearance == original)
        for value: Any in ["", "unknown", -1, ["cherry"], NSNull(), String(repeating: "x", count: 8192)] as [Any] {
            var invalid = legacy
            invalid["documentTheme"] = value
            let result = try roundTrip(state, appearance: invalid)
            #expect(result.appearance == original && result.serif)
        }
    }

    @Test("旧版设置继续生效，雾青默认跟随系统，保留原有阅读偏好")
    func legacy() throws {
        let loaded = try roundTrip(LocalState(serif: true, focusSerif: false, lastFocus: false, size: .large))
        #expect(loaded.appearance == nil)
        let appearance = loaded.appearance ?? MistAppearance()
        #expect(appearance.tone.scheme == nil)
        #expect(appearance.glass)
        #expect(loaded.serif && loaded.focusSerif == false && !loaded.prefersFocus && loaded.size == .large)
    }

    @Test("用户明暗与玻璃设置可独立保存，重启后还原")
    func preferences() throws {
        for tone in MistAppearance.Tone.allCases {
            for enabled in [true, false] {
                var appearance = MistAppearance()
                appearance.tone = tone
                appearance.glass = enabled
                let state = LocalState(appearance: appearance, lastFocus: true)
                let saved = try roundTrip(state)
                #expect(saved.appearance == appearance && saved.prefersFocus)
                switch tone {
                case .system: #expect(saved.appearance?.tone.scheme == nil)
                case .light: #expect(saved.appearance?.tone.scheme == .light)
                case .dark: #expect(saved.appearance?.tone.scheme == .dark)
                }
            }
        }
    }

    @Test("忽略不支持的外观字段，不影响有效设置或其它外观开关")
    func invalidPresentation() throws {
        let legacy = LocalState(lastFocus: false, size: .extraLarge)
        let invalid: [Any] = ["", ["tone": ""], ["glass": -1], ["tone": String(repeating: "x", count: 800)],
                              ["tone": ["light"]], ["glass": "yes"], NSNull()]
        for field in invalid {
            let loaded = try roundTrip(legacy, appearance: field)
            #expect((loaded.appearance ?? MistAppearance()) == MistAppearance())
            #expect(!loaded.prefersFocus && loaded.size == .extraLarge)
        }
        let newer = try roundTrip(legacy, appearance: ["tone": "future", "glass": false] as [String: Any])
        #expect(newer.appearance?.tone == .system && newer.appearance?.glass == false)
        let partial = try roundTrip(legacy, appearance: ["tone": "dark", "glass": 40] as [String: Any])
        #expect(partial.appearance?.tone == .dark && partial.appearance?.glass == true)
    }

    @Test("用户开关、系统减少透明度与提高对比度的优先顺序一致")
    func materials() {
        let states = [true, false]
        for native in states {
            for enabled in states {
                for reduce in states {
                    for increase in states {
                        let choice = MistMaterial.resolve(enabled: enabled, reduced: reduce,
                                                          increasedContrast: increase, native: native)
                        if !enabled || reduce || increase { #expect(choice == .solid) }
                        else if native { #expect(choice == .liquid) }
                        else { #expect(choice == .frosted) }
                    }
                }
            }
        }
    }
}
