import SwiftUI
import IsleCore
import IsleStorage

/// User decisions carry the exact client snapshot displayed by the panel.
enum MCPClientDecision {
    static let invalidation = "受影响客户端的计划快照和笔记提案权限将失效，待审提案会清除。已核准的本机草稿保留。"
    case issue(String, MCPClientSelection, MCPAccess.Client?)
    case remove(MCPAccess.Client)
    case discard
    case transfer(MCPAccess.Client, Shelf, MCPAccess.Grant)

    var title: String {
        switch self {
        case .issue(let name, _, nil): return "创建「\(name)」并复制专属配置？"
        case .issue(let name, _, _): return "换发「\(name)」的凭据并复制新配置？"
        case .remove(let client): return "移除「\(client.name)」并撤销其全部权限？"
        case .discard: return "清除全部未转入的旧授权？"
        case .transfer(let client, let shelf, _): return "将「\(shelf.displayName)」的旧授权转给「\(client.name)」？"
        }
    }

    var detail: String {
        switch self {
        case .issue(_, let selection, let old):
            let effect = old == nil ? "新客户端暂时无权读取资料。" : "旧凭据立即失效，保留知识库范围。" + Self.invalidation
            return effect + "将按 \(selection.client.rawValue) 的 \(selection.privateRecipe.label) 格式复制一次。仅粘贴到个人配置文件，勿发给他人或提交到仓库。"
        case .remove: return "该客户端的旧配置将失效。其他客户端的权限不变，已发送的内容无法收回。" + Self.invalidation
        case .discard: return "已转入的授权、知识库和原始资料保持不变。"
        case .transfer(_, _, let grant):
            let scope = grant.folderIDs.map { "所选 \($0.count) 个文件夹及其下级" } ?? "整个知识库"
            let mode = grant.imagePreviews ? "包含图片预览" : "仅文字"
            return "\(scope) · \(mode)。移入和新建的内容也可读取，客户端可能将结果发给模型。" + Self.invalidation
        }
    }

    var button: String {
        switch self {
        case .issue: return "生成并复制"
        case .remove: return "移除客户端"
        case .discard: return "清除旧授权"
        case .transfer: return "确认转入"
        }
    }

    var role: ButtonRole? {
        switch self {
        case .remove, .discard, .issue(_, _, .some): return .destructive
        default: return nil
        }
    }
}

@MainActor
final class MCPPrivateClipboard {
    static let shared = MCPPrivateClipboard(board: .general)
    static var concealedType: NSPasteboard.PasteboardType { Policy.concealed }
    nonisolated static let lifetimeSeconds = 60
    private let board: NSPasteboard
    private var ownVersion: Int?
    private var timer: Task<Void, Never>?

    init(board: NSPasteboard) { self.board = board }

    private enum Policy {
        static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        static let error = Problem("凭据已生成，但无法复制。请在连接客户端中换发后重试。")
    }

    func copy(_ text: String) throws {
        board.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        guard item.setData(Data(), forType: Policy.concealed), item.setString(text, forType: .string),
              board.writeObjects([item]) else { throw Policy.error }
        ownVersion = board.changeCount
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(MCPPrivateClipboard.lifetimeSeconds)) }
            catch { return }
            self?.clear()
        }
    }

    func clear() {
        timer?.cancel()
        timer = nil
        if let ownVersion, board.changeCount == ownVersion { board.clearContents() }
        ownVersion = nil
    }
}

extension MCPAudit.Event {
    func displayRow(clients: [MCPAccess.Client]) -> ActivityHistoryList.Row {
        let state: String
        switch outcome {
        case .allowed: state = "已允许"
        case .denied: state = "已拒绝"
        case .failed: state = "未完成"
        case .cancelled: state = "已取消"
        }
        let name = clientID.map { id in
            clients.first { $0.id == id }?.name ?? "已移除 · \(id.uuidString.prefix(8))"
        } ?? "未验证客户端"
        return .init(id: id, date: date, title: name, detail: tool, status: state, success: outcome == .allowed)
    }
}
