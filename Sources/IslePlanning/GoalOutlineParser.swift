import CryptoKit
import Foundation
import IsleCore

// MARK: - Local Markdown Outline Batch Breakdown Parser (Section 06 / A09)

package struct GoalExistingTaskCandidate: Identifiable, Equatable, Sendable {
    package let id: UUID
    package let title: String
    package let projectName: String?
    package let origin: GoalSourceOrigin

    package init(id: UUID, title: String, projectName: String? = nil, origin: GoalSourceOrigin = .local) {
        self.id = id
        self.title = title
        self.projectName = projectName
        self.origin = origin
    }
}

package enum GoalOutlineIssue: Equatable, Sendable {
    case missingParent
    case ambiguousPosition
    case duplicateInOutline(firstLine: Int)
    case exceedsLimit
    case emptyTitle
    case alreadyCompletedDefaultUnselected

    package var label: String {
        switch self {
        case .missingParent: "缩进缺少上级条目"
        case .ambiguousPosition: "原文定位含糊，请回到原文核对"
        case .duplicateInOutline(let firstLine): "与第 \(firstLine) 行标题重复"
        case .exceedsLimit: "超出单次批量上限（最多 \(GoalCyclePolicy.maxOutlineItems) 项）"
        case .emptyTitle: "标题为空，已跳过"
        case .alreadyCompletedDefaultUnselected: "原文已完成，默认不勾选"
        }
    }
}

package struct GoalOutlinePreviewRow: Identifiable, Equatable, Sendable {
    package let id: UUID
    package let lineNumber: Int
    package let indentLevel: Int
    package let parentRowID: UUID?
    package let title: String
    package let isHeading: Bool
    package let isCompletedInSource: Bool
    package var selected: Bool
    package var boundExistingTaskID: UUID?
    package let similarCandidates: [GoalExistingTaskCandidate]
    package let issues: [GoalOutlineIssue]
    package var targetProjectID: String?
    package var candidateWeekIndex: Int?

    package var hasBlockingIssue: Bool {
        issues.contains { issue in
            switch issue {
            case .missingParent, .ambiguousPosition, .exceedsLimit, .emptyTitle: true
            case .duplicateInOutline, .alreadyCompletedDefaultUnselected: false
            }
        }
    }
}

package struct GoalOutlinePreview: Equatable, Sendable {
    package let id: UUID
    package let documentKey: GoalDocumentRef
    package let documentModified: Date
    package let contentDigest: Data
    package let goalID: UUID
    package let goalVersion: Int
    package let workScopeSignature: String
    package var rows: [GoalOutlinePreviewRow]
    package let skippedNonActionLineCount: Int
    package let exceededLimit: Bool

    package func matchesSource(body: String, modified: Date) -> Bool {
        modified == documentModified && GoalOutlineParser.digest(body) == contentDigest
    }
}

package enum GoalOutlineParser {
    private enum Limits {
        static let suggestions = 5
        static let indentWidth = 2
        static let maxHeadingDepth = 6
        static let codeBlockIndent = 4
    }

    package static func digest(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    /// Parses a Markdown document or selection into an editable batch preview.
    /// - Skips fenced code blocks, indented code blocks, blockquotes, rules, and blank lines.
    /// - Completed checkboxes (`- [x]`) are parsed for visibility but default to unselected.
    /// - Surfaces similar existing tasks for explicit manual binding — NEVER auto-merges by title.
    /// - Never modifies or writes back to the source Markdown document.
    package static func parse(
        text: String,
        documentKey: GoalDocumentRef,
        documentModified: Date,
        goalID: UUID,
        goalVersion: Int,
        workScopeSignature: String,
        existingTasks: [GoalExistingTaskCandidate] = [],
        defaultProjectID: String? = nil,
        defaultWeekIndex: Int? = nil
    ) throws -> GoalOutlinePreview {
        guard text.utf8.count <= Policy.maxRecord, goalVersion > .zero,
              !workScopeSignature.isEmpty else {
            throw GoalCyclePolicy.ValidationError(field: "来源文档", message: "笔记超过预览上限，或目标与工作范围已失效。")
        }
        try GoalCyclePolicy.validateDate(documentModified, field: "来源版本")
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var rows = [GoalOutlinePreviewRow]()
        var inFence = false
        var fenceChar: Character = "`"
        var skipped = 0
        var exceeded = false

        // Track heading and list stacks for parent resolution.
        var headingStack = [(level: Int, rowID: UUID, depth: Int)]()
        var listStack = [(indent: Int, rowID: UUID)]()
        var firstSeenLineByNormalizedTitle = [String: Int]()

        let existingNormalized: [(key: String, candidate: GoalExistingTaskCandidate)] = existingTasks.map {
            (normalize($0.title), $0)
        }

        for (idx, rawLine) in lines.enumerated() {
            try Task.checkCancellation()
            // One explicit over-limit row suffices. Never expand the rest of
            // an oversized document into a title-by-task search.
            if exceeded { break }
            let lineNo = idx + 1
            let trimmedLeft = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            let leadingSpaces = rawLine.prefix(while: { $0 == " " || $0 == "\t" })

            // Handle fenced code blocks (``` or ~~~)
            if trimmedLeft.hasPrefix("```") || trimmedLeft.hasPrefix("~~~") {
                guard let marker = trimmedLeft.first else { continue }
                if !inFence {
                    inFence = true
                    fenceChar = marker
                } else if marker == fenceChar {
                    inFence = false
                }
                skipped += 1
                listStack.removeAll()
                continue
            }
            if inFence {
                skipped += 1
                continue
            }

            let clean = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty {
                skipped += 1
                continue
            }

            // Skip blockquotes and horizontal rules
            if trimmedLeft.hasPrefix(">") || isHorizontalRule(clean) {
                skipped += 1
                listStack.removeAll()
                continue
            }

            // Check Markdown heading (# ... ######)
            if let heading = parseHeading(String(trimmedLeft)) {
                listStack.removeAll()
                while let last = headingStack.last, last.level >= heading.level {
                    headingStack.removeLast()
                }
                let parentID = headingStack.last?.rowID
                let depth = headingStack.count
                let rowID = UUID()
                var issues = [GoalOutlineIssue]()
                if rows.count >= GoalCyclePolicy.maxOutlineItems {
                    exceeded = true
                    issues.append(.exceedsLimit)
                }
                let norm = normalize(heading.title)
                if let first = firstSeenLineByNormalizedTitle[norm] {
                    issues.append(.duplicateInOutline(firstLine: first))
                } else {
                    firstSeenLineByNormalizedTitle[norm] = lineNo
                }
                let similar = exceeded ? [] : findSimilar(normalizedTitle: norm, among: existingNormalized)
                let row = GoalOutlinePreviewRow(
                    id: rowID,
                    lineNumber: lineNo,
                    indentLevel: depth,
                    parentRowID: parentID,
                    title: heading.title,
                    isHeading: true,
                    isCompletedInSource: false,
                    selected: !exceeded,
                    boundExistingTaskID: nil,
                    similarCandidates: similar,
                    issues: issues,
                    targetProjectID: defaultProjectID,
                    candidateWeekIndex: defaultWeekIndex
                )
                rows.append(row)
                headingStack.append((heading.level, rowID, depth))
                continue
            }

            // Skip indented code blocks (4+ spaces when not inside an active list)
            let spaceWidth = indentWidth(String(leadingSpaces))
            if listStack.isEmpty && spaceWidth >= Limits.codeBlockIndent && parseListItem(String(trimmedLeft)) == nil {
                skipped += 1
                continue
            }

            // Parse bullet, ordered, or checkbox list item
            guard let item = parseListItem(String(trimmedLeft)) else {
                skipped += 1
                listStack.removeAll()
                continue
            }

            let indentLevel = spaceWidth / Limits.indentWidth
            var issues = [GoalOutlineIssue]()
            if item.title.isEmpty {
                issues.append(.emptyTitle)
                skipped += 1
                continue
            }

            // Detect missing parent when indent jumps more than 1 level past current stack.
            if indentLevel > listStack.count {
                issues.append(.missingParent)
            }
            while listStack.count > indentLevel {
                listStack.removeLast()
            }
            let parentID = listStack.last?.rowID ?? headingStack.last?.rowID
            if item.isCompleted {
                issues.append(.alreadyCompletedDefaultUnselected)
            }
            if rows.count >= GoalCyclePolicy.maxOutlineItems {
                exceeded = true
                issues.append(.exceedsLimit)
            }
            let norm = normalize(item.title)
            if let first = firstSeenLineByNormalizedTitle[norm] {
                issues.append(.duplicateInOutline(firstLine: first))
            } else {
                firstSeenLineByNormalizedTitle[norm] = lineNo
            }
            let similar = exceeded ? [] : findSimilar(normalizedTitle: norm, among: existingNormalized)
            let rowID = UUID()
            let row = GoalOutlinePreviewRow(
                id: rowID,
                lineNumber: lineNo,
                indentLevel: headingStack.count + min(indentLevel, listStack.count),
                parentRowID: parentID,
                title: item.title,
                isHeading: false,
                isCompletedInSource: item.isCompleted,
                selected: !item.isCompleted && !exceeded && !issues.contains(.missingParent),
                boundExistingTaskID: nil,
                similarCandidates: similar,
                issues: issues,
                targetProjectID: defaultProjectID,
                candidateWeekIndex: defaultWeekIndex
            )
            rows.append(row)
            if !issues.contains(.missingParent) {
                listStack.append((indentLevel, rowID))
            }
        }

        return GoalOutlinePreview(
            id: UUID(),
            documentKey: documentKey,
            documentModified: documentModified,
            contentDigest: digest(text),
            goalID: goalID,
            goalVersion: goalVersion,
            workScopeSignature: workScopeSignature,
            rows: rows,
            skippedNonActionLineCount: skipped,
            exceededLimit: exceeded
        )
    }

    /// Re-verifies document edition, work scope, and goal version right before committing (A09).
    package static func validateBeforeCommit(
        preview: GoalOutlinePreview,
        currentBody: String,
        currentModified: Date,
        currentGoalVersion: Int,
        currentWorkScopeSignature: String
    ) throws {
        guard preview.matchesSource(body: currentBody, modified: currentModified) else {
            throw GoalCyclePolicy.ValidationError(field: "来源文档", message: "来源笔记原文已变更，旧预览已停止。请重新预览并确认。")
        }
        guard preview.goalVersion == currentGoalVersion else {
            throw GoalCyclePolicy.ValidationError(field: "目标版本", message: "目标版本已变更，请重新预览。")
        }
        guard preview.workScopeSignature == currentWorkScopeSignature else {
            throw GoalCyclePolicy.ValidationError(field: "工作范围", message: "工作范围已变更，请重新预览。")
        }
        let selected = preview.rows.filter(\.selected)
        guard !selected.isEmpty else {
            throw GoalCyclePolicy.ValidationError(field: "拆解条目", message: "请至少选择一项有效条目。")
        }
        guard selected.count <= GoalCyclePolicy.maxOutlineItems else {
            throw GoalCyclePolicy.ValidationError(field: "拆解条目", message: "单次批量拆解不能超过 \(GoalCyclePolicy.maxOutlineItems) 项。")
        }
        var parents = Set<UUID>()
        var bound = Set<UUID>()
        var lastLine = Int.zero
        for row in selected {
            guard row.lineNumber > lastLine, !parents.contains(row.id) else {
                throw GoalCyclePolicy.ValidationError(field: "拆解条目", message: "来源行次序或标识无效，请重新生成预览。")
            }
            lastLine = row.lineNumber
            if let parent = row.parentRowID, !parents.contains(parent) {
                throw GoalCyclePolicy.ValidationError(field: "第 \(row.lineNumber) 行", message: "请同时勾选上级条目，或取消此子项。")
            }
            parents.insert(row.id)
            if let task = row.boundExistingTaskID {
                guard row.similarCandidates.contains(where: { $0.id == task }), bound.insert(task).inserted else {
                    throw GoalCyclePolicy.ValidationError(field: "第 \(row.lineNumber) 行", message: "已有任务不可用或已被另一行选中。")
                }
            }
            if row.hasBlockingIssue {
                throw GoalCyclePolicy.ValidationError(field: "第 \(row.lineNumber) 行", message: row.issues.first?.label ?? "条目存在阻塞问题。")
            }
            _ = try GoalCyclePolicy.validateSingleLine(row.title, field: "第 \(row.lineNumber) 行标题", limit: GoalCyclePolicy.maxTitle, allowEmpty: false)
        }
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func indentWidth(_ spaces: String) -> Int {
        spaces.reduce(0) { $0 + ($1 == "\t" ? Limits.indentWidth : 1) }
    }

    private static func isHorizontalRule(_ clean: String) -> Bool {
        guard clean.count >= 3 else { return false }
        let chars = Set(clean.filter { !$0.isWhitespace })
        guard chars.count == 1, let c = chars.first, c == "-" || c == "*" || c == "_" else { return false }
        return clean.filter { $0 == c }.count >= 3
    }

    private static func parseHeading(_ line: String) -> (level: Int, title: String)? {
        let hashes = line.prefix(while: { $0 == "#" })
        guard (1...Limits.maxHeadingDepth).contains(hashes.count) else { return nil }
        let rest = line.dropFirst(hashes.count)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let title = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return (hashes.count, title)
    }

    private static func parseListItem(_ line: String) -> (title: String, isCompleted: Bool)? {
        var remainder: Substring?
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
            remainder = line.dropFirst(2)
        } else {
            let digits = line.prefix(while: { $0.isASCII && $0.isNumber })
            if !digits.isEmpty {
                let afterDigits = line.dropFirst(digits.count)
                if afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
                    remainder = afterDigits.dropFirst(2)
                }
            }
        }
        guard var body = remainder else { return nil }
        var completed = false
        if body.hasPrefix("[ ] ") {
            body = body.dropFirst(4)
        } else if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
            completed = true
            body = body.dropFirst(4)
        }
        let title = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return (title, completed)
    }

    private static func findSimilar(
        normalizedTitle: String,
        among candidates: [(key: String, candidate: GoalExistingTaskCandidate)]
    ) -> [GoalExistingTaskCandidate] {
        guard !normalizedTitle.isEmpty else { return [] }
        var result = [GoalExistingTaskCandidate]()
        for entry in candidates where !entry.key.isEmpty {
            if entry.key == normalizedTitle || entry.key.contains(normalizedTitle) || normalizedTitle.contains(entry.key) {
                result.append(entry.candidate)
                if result.count == Limits.suggestions { break }
            }
        }
        return result
    }
}
