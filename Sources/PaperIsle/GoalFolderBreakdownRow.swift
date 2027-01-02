import Foundation
import IsleCore
import IslePlanning

struct GoalFolderBreakdownRow: Identifiable, Sendable {
    private enum Copy {
        static let field = "子文件夹名称"
        static let invalidFolder = "请选择本地非符号链接文件夹。"
        static let readFailed = "读取子文件夹失败。"
        static let emptyFolder = "所选文件夹下没有可用的子文件夹。"
        static let tooManyFolders = "子文件夹数量超过上限。"
        static let duplicateFolder = "子文件夹名称存在重复。"
    }

    let title: String
    var selected: Bool
    var week: Int
    var id: String { title }

    static func scan(_ url: URL, excluding: Set<String>, week: Int) throws -> [Self] {
        try Task.checkCancellation()
        guard url.isFileURL else { throw Problem(Copy.invalidFolder) }
        let root = URL(fileURLWithPath: url.path, isDirectory: false)
        let rootKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let rootValues = try? root.resourceValues(forKeys: rootKeys),
              rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
            throw Problem(Copy.invalidFolder)
        }
        let itemKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isHiddenKey, .nameKey]
        var failed = false
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(itemKeys),
            options: [.skipsSubdirectoryDescendants, .skipsPackageDescendants, .skipsHiddenFiles],
            errorHandler: { _, _ in failed = true; return false }
        ) else { throw Problem(Copy.readFailed) }
        var titles: [String] = []
        var seen: Set<String> = []
        while let entry = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            guard let values = try? entry.resourceValues(forKeys: itemKeys) else { throw Problem(Copy.readFailed) }
            guard values.isHidden != true, values.isSymbolicLink != true,
                  values.isPackage != true, values.isDirectory == true else { continue }
            if titles.count >= GoalCyclePolicy.maxOutlineItems { throw Problem(Copy.tooManyFolders) }
            let title = try GoalCyclePolicy.validateSingleLine(values.name ?? entry.lastPathComponent, field: Copy.field, limit: GoalCyclePolicy.maxTitle)
            guard seen.insert(title).inserted else { throw Problem(Copy.duplicateFolder) }
            titles.append(title)
        }
        if failed { throw Problem(Copy.readFailed) }
        guard !titles.isEmpty else { throw Problem(Copy.emptyFolder) }
        titles.sort {
            let order = $0.localizedStandardCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
        return titles.map { Self(title: $0, selected: !excluding.contains($0), week: week) }
    }

    static func distribute(_ rows: inout [Self], start: Int, end: Int) {
        let range = GoalCyclePolicy.executionWeeksRange
        guard range.contains(start), range.contains(end), start <= end else { return }
        let selected = rows.indices.filter { rows[$0].selected }
        guard !selected.isEmpty else { return }
        let weekCount = end - start + 1
        let (base, remainder) = selected.count.quotientAndRemainder(dividingBy: weekCount)
        var cursor = 0
        for offset in 0..<weekCount {
            let count = base + (offset < remainder ? 1 : 0)
            guard count > 0 else { break }
            for _ in 0..<count {
                rows[selected[cursor]].week = start + offset
                cursor += 1
            }
        }
    }
}
