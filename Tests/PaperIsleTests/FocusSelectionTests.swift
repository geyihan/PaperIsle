import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct FocusSelectionTests {
    @Test func oldSettingsFollowExplicitChoiceAndNewOnesPreferFocus() throws {
        #expect(LocalState().prefersFocus)
        let user = LocalState(lastFocus: false)
        let loaded = try JSONDecoder().decode(LocalState.self, from: JSONEncoder().encode(user))
        #expect(!loaded.prefersFocus)
        #expect(LocalState(lastFocus: true, lastBrowse: .all).prefersFocus)
    }

    @Test func switcherKeepsExistingScopeOrderAndLibraryIdentity() throws {
        let article = Document(title: "API 验收", body: "用例")
        let rows = ["部门", "个人"].map { name in
            Entry(library: Library(id: UUID(), name: name, revision: UUID(), root: FileManager.default.temporaryDirectory,
                                   documents: [article]), mode: .readOnly, doc: article)
        }
        let matches = try FocusSelection.matches(" api ", in: rows)
        #expect(matches.map(\.id) == rows.map(\.id))
        #expect(Set(matches.map(\.id)).count == 2)
        #expect(FocusSelection.submitted("   ", in: rows) == nil)
        #expect(FocusSelection.submitted("不存在", in: rows) == nil)
        #expect(FocusSelection.submitted("验收", in: rows)?.id == rows.first?.id)
        #expect(try FocusSelection.matches("", in: rows).count == rows.count)
        #expect(try FocusSelection.matches("用例", in: rows).isEmpty)
        #expect(throws: Problem.self) { _ = try FocusSelection.matches("\n", in: rows) }
        #expect(throws: Problem.self) { _ = try FocusSelection.matches(String(repeating: "a", count: Policy.maxQuery+1), in: rows) }
    }
}
