import Darwin
import Foundation
import IsleCore
import OSLog

enum DraftPolicy: LocalArchivePolicy {
    static let file = "drafts.json"
    static let schema = 1
    static let pictureSchema = 2
    static let maxItems = 64
    // Background writes can overlap a short shared lock held by a grant preview.
    static let lockRetryMicroseconds: [useconds_t] = [2_000, 4_000, 8_000, 16_000, 32_000]
    // Only an outstanding checkpoint after a committed change gets extra
    // attempts. Wait outside the shared draft queue so other tabs can write.
    static let checkpointRetries: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]
    struct Contention: LocalizedError {
        var errorDescription: String? { "草稿箱正忙，最新输入尚未暂存。" }
    }
    static let maxBytes = 16 * Policy.mebibyte
    static let scalarBytes = MemoryLayout<Unicode.Scalar>.size
    static let forbiddenBody = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
    static let filenameSeparators = CharacterSet(charactersIn: "/\\")
    static let unavailable = Problem("本机草稿文件无法安全读取或写入，已保留原文件。")
    static let invalid = Problem("草稿内容格式无效，或包含过长的字段。")
    static let badAttachment = Problem("草稿附带的资料名称无效或数量超限，未暂存。")
    static let stale = Problem("草稿已变化，请重新打开草稿箱核对。")
    static let changed = Problem("原文、知识库或目标文件夹已变化，未覆盖草稿。")
    static let full = Problem("本机最多暂存 \(maxItems) 条草稿，共 \(maxBytes / Policy.mebibyte) MiB，已有草稿仍保留。")
    static let writeFailure = Problem("草稿未能写入，请检查本机目录权限和剩余磁盘空间。")
    static let log = Logger(subsystem: Policy.subsystem, category: "drafts")
}
