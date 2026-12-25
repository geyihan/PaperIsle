import Foundation
import IsleCore

/// A preview contains values only. No lock, open descriptor or staged file
/// survives while the user considers the changes.
package struct PublicationPlan: Sendable {
    package let source: Library
    package let folderID: UUID?
    package let preview: Library
    package let previous: Library?
    /// Manifest plus all reachable content, counting shared originals once.
    package let bytes: Int
    package let manifestDigest: String
    package let previousDigest: String?
    let sourceDigest: String
    let sourceDirectory: LibraryFiles.Identity
    let targetDirectory: LibraryFiles.Identity
}

enum PublicationIssue {
    static let conflict = Problem("共享库标识、版本或清单已变化，请核对共享目录。没有覆盖其他人的修改。")
    static let invalidTarget = Problem("共享库需要独立的库标识和有效的发布记录。")
    static let stale = Problem("预览后知识库或共享目录已变化，请重新检查再发布。")
    static let unavailable = Problem("无法核对来源或共享目录，请确认目录已挂载并具备读取权限。")
}
