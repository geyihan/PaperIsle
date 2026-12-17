import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("图标与颜色的本机设置")
struct PlaceIconPreferencesTests {
    private enum Sample {
        static let name = "学习", child = "归档", changed = "新名称"
        static let symbol = PlaceIconStyle(symbol: "star")
        static let tint = PlaceIconStyle(hex: "#FF0066")
        static let custom = PlaceIconStyle(symbol: "book", hex: tint.hex)
        static let invalid = "unsupported", badHex = "#FF00"
        static let records = "placeIcons", style = "style", target = "target"
        static let symbolKey = "symbol", hex = "hex", shortcut = "sidebar", one = 1
    }
    private typealias S = Sample
    private typealias Target = PlaceIconTarget

    private let library = UUID(), other = UUID(), folder = UUID()
    private var settings: URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) }
    private var root: Scope { .library(library) }
    private var child: Scope { .folder(library, folder) }
    private var second: Scope { .folder(other, folder) }

    private func shelf(id: UUID, mode: AccessMode, url: URL, moved: Bool = false) -> Shelf {
        let parent = LibraryFolder(name: S.name)
        let leaf = LibraryFolder(id: folder, name: moved ? S.changed : S.child, parentID: moved ? parent.id : nil)
        let value = Library(id: id, name: moved ? S.changed : S.name, revision: UUID(), root: url,
                            documents: [], folders: [parent, leaf])
        return Shelf(library: value, mode: mode)
    }

    @Test("保存再读取后，跨库同标识、库根与子目录的覆盖仍独立，取消挂载只移除当前库")
    func roundTrip() throws {
        let file = settings
        defer { try? FileManager.default.removeItem(at: file) }
        var state = LocalState()
        #expect(state.placeIcon(in: child).isEmpty)
        var icons = PlaceIconPreferences()
        try icons.set(S.symbol, in: .place(root))
        try icons.set(S.tint, in: .place(child))
        try icons.set(S.custom, in: .place(second))
        try icons.set(S.symbol, in: .sidebar(.plans))
        state.placeIcons = icons
        state.order = .title
        try state.save(to: file)
        var loaded = try LocalState.read(from: file)
        #expect(loaded.placeIcon(in: root) == S.symbol)
        #expect(loaded.placeIcon(in: child) == S.tint)
        #expect(loaded.placeIcon(in: second) == S.custom)
        loaded.forgetFolderViews(library: library)
        #expect(loaded.placeIcon(in: root).isEmpty && loaded.placeIcon(in: child).isEmpty)
        #expect(loaded.placeIcon(in: second) == S.custom && loaded.order == .title)
        #expect(loaded.placeIcon(in: .sidebar(.plans)) == S.symbol)
    }

    @Test("四种挂载模式均可设置本机外观，改名和移动保留，过期索引、删除和离线拒绝写入")
    func identity() throws {
        let file = settings
        for mode in [AccessMode.local, .editor, .readOnly, .example] {
            let initial = shelf(id: library, mode: mode, url: file)
            let moved = shelf(id: library, mode: mode, url: file, moved: true)
            let old = [library: LibraryIndex(initial.library)]
            let current = [library: LibraryIndex(moved.library)]
            var state = LocalState()
            state.placeIcons = try state.updatedPlaceIcons(S.custom, in: .place(child), shelves: [initial], indexes: old)
            #expect(state.placeIcon(in: .folder(moved.id, folder)) == S.custom)
            #expect(throws: Problem.self) {
                try state.updatedPlaceIcons(S.tint, in: .place(child), shelves: [moved], indexes: old)
            }
            #expect(throws: Problem.self) {
                try state.updatedPlaceIcons(S.tint, in: .place(.folder(library, UUID())), shelves: [moved], indexes: current)
            }
            #expect(throws: Problem.self) {
                try state.updatedPlaceIcons(S.tint, in: .place(root), shelves: [], indexes: current)
            }
            #expect(state.placeIcon(in: child) == S.custom)
            let reset = try state.updatedPlaceIcons(PlaceIconStyle(), in: .place(child), shelves: [moved], indexes: current)
            #expect(reset == nil)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("重新挂载同一库保留图标，原路径改为另一知识库移除旧标识的偏好")
    func replacement() throws {
        let file = settings
        let first = shelf(id: library, mode: .editor, url: file)
        let replacement = shelf(id: other, mode: .editor, url: file)
        var state = LocalState()
        try state.register(first)
        state.placeIcons = try state.updatedPlaceIcons(S.custom, in: .place(root), shelves: [first],
                                                       indexes: [library: LibraryIndex(first.library)])
        try state.register(first)
        #expect(state.placeIcon(in: root) == S.custom)
        try state.register(replacement)
        #expect(state.placeIcons == nil && state.mounts == [replacement.mount])
    }

    @Test("固定入口彼此独立，最近访问单独设置，删除智能规则只清除对应图标")
    func navigation() throws {
        let rule = SmartRule(name: S.name, query: S.child)
        let smart = Scope.smart(rule.id)
        var state = LocalState(rules: [rule])
        for action in SidebarIcon.allCases {
            let key = Target.sidebar(action)
            let style = action == .recent ? S.tint : S.symbol
            state.placeIcons = try state.updatedPlaceIcons(style, in: key, shelves: [], indexes: [:])
        }
        #expect(state.placeIcon(in: .all) == S.symbol && state.placeIcon(in: .saved) == S.symbol)
        #expect(state.placeIcon(in: .sidebar(.recent)) == S.tint)
        state.placeIcons = try state.updatedPlaceIcons(S.custom, in: .place(smart), shelves: [], indexes: [:])
        #expect(state.placeIcon(in: smart) == S.custom)
        state.removeSmartRule(rule.id)
        #expect(state.placeIcon(in: smart).isEmpty && state.rules?.isEmpty == true)
        #expect(throws: Problem.self) { try state.updatedPlaceIcons(S.symbol, in: .place(smart), shelves: [], indexes: [:]) }
        #expect(state.placeIcon(in: .sidebar(.today)) == S.symbol)
    }

    @Test("非法记录和未知枚举按条跳过，重复项保留首个有效值，旧设置、错误容器与超限不损坏挂载和收藏")
    func decoding() throws {
        let file = settings
        defer { try? FileManager.default.removeItem(at: file) }
        let mount = Mount(id: library, path: file.path, mode: .readOnly)
        let key = EntryKey(library: library, document: UUID())
        let state = LocalState(mounts: [mount], favorites: [key])
        try state.save(to: file)
        #expect(try LocalState.read(from: file).placeIcons == nil)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var icons = PlaceIconPreferences()
        try icons.set(S.custom, in: .place(child))
        let rows = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(icons)) as? [[String: Any]])
        let valid = try #require(rows.first)
        var unknown = valid, invalid = valid, badTarget = valid, duplicate = valid
        unknown[S.style] = [S.symbolKey: S.invalid]
        invalid[S.style] = [S.hex: S.badHex]
        badTarget[S.target] = [S.shortcut: S.invalid]
        duplicate[S.style] = [S.symbolKey: S.symbol.symbol]
        json[S.records] = [unknown, NSNull(), invalid, badTarget, valid, duplicate] as [Any]
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let restored = try LocalState.read(from: file)
        #expect(restored.placeIcons == icons)
        let oversized = Array(repeating: valid, count: PlaceIconPreferences.limit + S.one)
        for input in [oversized, S.invalid] as [Any] {
            json[S.records] = input
            try JSONSerialization.data(withJSONObject: json).write(to: file)
            let loaded = try LocalState.read(from: file)
            #expect(loaded.placeIcon(in: child).isEmpty)
            #expect(loaded.mounts == [mount] && loaded.favorites == [key])
        }
    }

    @Test("超限拒绝新目标，保留已有记录，仍可改色和恢复默认")
    func capacity() throws {
        var icons = PlaceIconPreferences()
        let target = Target.place(child)
        try icons.set(S.custom, in: target)
        #expect(throws: Problem.self) { try icons.set(PlaceIconStyle(symbol: S.invalid), in: target) }
        #expect(throws: Problem.self) { try icons.set(PlaceIconStyle(hex: S.badHex), in: target) }
        for _ in S.one..<PlaceIconPreferences.limit {
            try icons.set(S.tint, in: .place(.folder(library, UUID())))
        }
        #expect(throws: Problem.self) { try icons.set(S.symbol, in: .place(root)) }
        #expect(icons.style(in: target) == S.custom)
        try icons.set(S.symbol, in: target)
        #expect(icons.style(in: target) == S.symbol)
        try icons.set(PlaceIconStyle(), in: target)
        try icons.set(S.tint, in: .place(root))
        #expect(icons.style(in: .place(root)) == S.tint && icons.style(in: target).isEmpty)
    }
}
