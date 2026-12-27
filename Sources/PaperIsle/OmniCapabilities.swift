import Foundation

/// 三态能力快照，用于记录已观测到的功能支持情况。
///
/// 各属性采用三态语义：`nil` 表示未知，`false` 表示不可用，`true` 表示已观测到可用。
///
/// - Important: 本类型仅反映能力观测结果，**不代表任何写入权限**。
///   **切勿信任缓存的能力状态作为授权依据**，执行写入或受限操作前必须进行实时权限校验。
struct OmniCapabilities: Codable, Equatable, Sendable {
    /// 可查询的能力项。
    enum Feature: CaseIterable, Sendable {
        case planned
        case deferred
        case sequential
        case autoComplete
        case drop
        case notes
        case append
        case perspectives
        case declarations
        case exclusive
        case window
        case windowFocus
        case contentTree
        case folderSelection
    }

    var planned: Bool? = nil
    var deferred: Bool? = nil
    var sequential: Bool? = nil
    var autoComplete: Bool? = nil
    var drop: Bool? = nil
    var notes: Bool? = nil
    var append: Bool? = nil
    var perspectives: Bool? = nil
    var declarations: Bool? = nil
    var exclusive: Bool? = nil
    var window: Bool? = nil
    var windowFocus: Bool? = nil
    var contentTree: Bool? = nil
    var folderSelection: Bool? = nil

    func supports(_ feature: Feature) -> Bool {
        switch feature {
        case .planned:
            planned == true
        case .deferred:
            deferred == true
        case .sequential:
            sequential == true
        case .autoComplete:
            autoComplete == true
        case .drop:
            drop == true
        case .notes:
            notes == true
        case .append:
            append == true
        case .perspectives:
            perspectives == true
        case .declarations:
            declarations == true
        case .window: window == true
        case .windowFocus: windowFocus == true
        case .contentTree: contentTree == true
        case .folderSelection: folderSelection == true
        case .exclusive:
            exclusive == true
        }
    }

    var canAppend: Bool {
        supports(.notes) && supports(.append)
    }
}
