import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct MarkdownTaskTests {
    private func format(_ input: String, range: NSRange? = nil) throws -> (String, NSRange) {
        let range = range ?? NSRange(location: 0, length: input.utf16.count)
        let edit = try MarkdownFormat.task.edit(in: input, selection: range)
        return (try edit.applying(to: input), edit.selection)
    }

    @Test func retainsCheckedItemsAndWhitespace() throws {
        let input = "## 例会\r\n待跟进\r\n  + [X] 已处理\r\n\t*\t确认\r\n\r\n- [ ] 校对\r\n"
        let expected = "## 例会\r\n- [ ] 待跟进\r\n  + [X] 已处理\r\n\t*\t[ ] 确认\r\n\r\n- [ ] 校对\r\n"
        let (result, range) = try format(input)
        #expect(result.utf8.elementsEqual(expected.utf8))
        #expect(try format(result, range: range).0 == expected)
        let tasks = try ChecklistParser.tasks(in: result)
        #expect(tasks.map(\.checked) == [false, true, false, false])
        #expect(tasks.allSatisfy { $0.heading == "例会" })
    }

    @Test func caretInEmptyLineAndEndOfDocument() throws {
        for input in ["", "引言\r\n", "引言\n  ", "上一行\n\n"] {
            let start = NSRange(location: input.utf16.count, length: 0)
            let (result, selection) = try format(input, range: start)
            #expect(result == input + MarkdownFormat.task.rawValue)
            #expect(selection == NSRange(location: result.utf16.count, length: 0))
            #expect(try format(result, range: selection).0 == result)
        }
    }

    @Test func onlySelectedParagraphsAreAffected() throws {
        let input = "行首\n  - 资料𠮷e\u{301}\r\n保留"
        let portion = "资料𠮷e\u{301}\r\n"
        let (value, selection) = try format(input, range: (input as NSString).range(of: portion))
        #expect(value == "行首\n  - [ ] 资料𠮷e\u{301}\r\n保留")
        #expect((value as NSString).substring(with: selection) == portion)
    }

    @Test func codeSamplesAreProtectedEvenWithPartialSelection() throws {
        let input = "介绍\n~~~~md\n示例\n~~~\n示例二\n~~~~\n结论"
        let inside = (input as NSString).range(of: "示例二")
        #expect(try format(input, range: inside).0 == input)
        #expect(try format(input).0 == "- [ ] 介绍\n~~~~md\n示例\n~~~\n示例二\n~~~~\n- [ ] 结论")
    }

    @Test func rejectsExpansionOverLimit() {
        let input = String(repeating: "文", count: Policy.maxNote)
        #expect(throws: Problem.self) { try format(input) }
    }
}
