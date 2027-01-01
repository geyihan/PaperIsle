import Foundation
import IsleCore

package enum MarkdownPolicy {
    package static let invalid = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
    package static let fieldBytes = Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size
    package static let stale = Problem("选区已变化，请重新选择正文。")
    package static let missing = Problem("正文中没有匹配项。")
    package static let limit = Problem("正文含非法控制字符，或超过 \(Policy.maxNote) 个字符或 \(Policy.maxRecord / Policy.mebibyte) MiB。")
    package static let queryLimit = Problem("查找和替换各限单行 \(Policy.maxQuery) 字，请检查输入。")
    package static let composition = Problem("请先完成当前输入，再执行此操作。")
    package static let singleLine = Problem("行内格式仅用于单行，请重新选择。")
    package static let backtick = Problem("所选文字内有反引号，无法直接添加行内代码。")

    // A UTF-16 code unit accounts for at most one grapheme and three UTF-8
    // bytes. Above either bound use the exact candidate, including both
    // neighbours: CRLF and combining sequences can merge across the edit.
    private static let maxBytesPerUnit = 3
    private static let guaranteedUnits = min(Policy.maxNote, Policy.maxRecord / maxBytesPerUnit)

    package static func preflight(_ body: NSString, range: NSRange, replacement: String) throws {
        guard range.location >= .zero, range.location <= body.length, range.length >= .zero,
              range.length <= body.length - range.location,
              replacement.utf8.count <= Policy.maxRecord,
              replacement.rangeOfCharacter(from: invalid) == nil else { throw limit }
        let remaining = body.length - range.length
        if remaining <= guaranteedUnits, replacement.utf16.count <= guaranteedUnits - remaining { return }
        try validate(body.replacingCharacters(in: range, with: replacement))
    }

    package static func validate(_ text: String) throws {
        guard text.utf8.count <= Policy.maxRecord,
              text.utf16.count <= Policy.maxNote || text.count <= Policy.maxNote,
              text.rangeOfCharacter(from: invalid) == nil else { throw limit }
    }

    package static func field(_ value: String) throws {
        guard value.utf8.count <= fieldBytes, value.count <= Policy.maxQuery,
              value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw queryLimit
        }
    }

    package static func check(_ range: NSRange, in text: String) throws {
        let body = text as NSString
        let length = body.length
        func boundary(_ offset: Int) -> Bool {
            // NSString treats CR and LF as separate boundaries. Swift and the
            // editor treat the pair as a single character.
            offset == length || (body.rangeOfComposedCharacterSequence(at: offset).location == offset &&
                String.Index(utf16Offset: offset, in: text).samePosition(in: text) != nil)
        }
        guard range.location >= 0, range.location <= length, range.length >= 0,
              range.length <= length - range.location,
              boundary(range.location), boundary(NSMaxRange(range))
        else { throw stale }
    }
}

/// AppKit selections are UTF-16 offsets. A toolbar command or a batch replacement
/// becomes one contiguous, undoable edit and an explicit post-edit selection.
package struct MarkdownEdit: Sendable {
    package let range: NSRange
    package let replacement: String
    package let selection: NSRange

    package init(range: NSRange, replacement: String, selection: NSRange) {
        self.range = range
        self.replacement = replacement
        self.selection = selection
    }

    package func applying(to text: String) throws -> String {
        try MarkdownPolicy.check(range, in: text)
        guard replacement.utf8.count <= Policy.maxRecord else { throw MarkdownPolicy.limit }
        let result = (text as NSString).replacingCharacters(in: range, with: replacement)
        try MarkdownPolicy.validate(result)
        try MarkdownPolicy.check(selection, in: result)
        return result
    }
}

package enum MarkdownFormat: String, CaseIterable, Sendable {
    case title = "# ", section = "## ", subsection = "### "
    case bold = "**", italic = "_", strike = "~~", code = "\u{60}"
    case quote = "> ", list = "- ", task = "- [ ] "
    case highlight = "==", formula = "$"
}
