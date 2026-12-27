import SwiftUI
import IsleCore

/// An append is accepted only once in the exact target edition. Check the
/// actual destination so this survives a restart without storing another copy
/// of a private note. Compare lines, never a substring of a different sentence.
enum FocusSendGuard {
    static let duplicate = Problem("目标已有这段文字，未重复追加。请先核对目标内容。")
    static let empty = Problem("请先选择非空的随手记文字。")

    static func validate(_ text: String) throws {
        try FocusJotPolicy.validate(text)
        guard !text.clean.isEmpty else { throw empty }
    }

    static func check(_ text: String, in existing: String) throws {
        try Task.checkCancellation()
        try validate(text)
        guard existing.utf8.count <= Policy.maxRecord else { throw PlanPolicy.invalid }
        guard !existing.isEmpty else { return }
        // Only the bounded selection is split. A failure table keeps repeated
        // lines linear even for long runs of identical checklist entries.
        let lines = text.clean.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { String($0).clean }
        guard !lines.isEmpty else { throw PlanPolicy.invalid }
        var fallback = Array(repeating: Int.zero, count: lines.count)
        var matched = Int.zero
        for index in lines.indices.dropFirst() {
            while matched > .zero && lines[matched] != lines[index] { matched = fallback[matched - 1] }
            if lines[matched] == lines[index] { matched += 1 }
            fallback[index] = matched
        }
        matched = .zero
        // Match the separator used by FocusAppendPatch, including CRLF
        // and uncommon Unicode line breaks. Never split an entire document.
        var rest = existing[...]
        while !rest.isEmpty {
            try Task.checkCancellation()
            let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
            let line = String(rest[..<end]).clean
            while matched > .zero && lines[matched] != line { matched = fallback[matched - 1] }
            if lines[matched] == line { matched += 1 }
            guard matched != lines.count else { throw duplicate }
            if end == rest.endIndex { break }
            rest = rest[rest.index(after: end)...]
        }
    }
}

struct FocusSendSheet: View {
    private enum Destination: String, CaseIterable {
        case document = "关联原文", daily = "工作日报草稿"
    }
    private enum UI {
        static let title = "追加选中的随手记", choose = "写入位置"
        static let hint = "只追加本次选中的文字。原随手记仍保留，计时和任务备注不变。"
        static let stale = "专注任务或所选文字无法核实，请返回随手记重新选择。"
        static let width: CGFloat = 640, minimumWidth: CGFloat = 480
        static let height: CGFloat = 620, minimumHeight: CGFloat = 460
    }
    @ObservedObject var model: Workspace
    let target: FocusMaterialTarget
    let text: String
    @Environment(\.dismiss) private var dismiss
    @UIState private var destination = Destination.document
    @UIState private var busy = false
    @UIState private var receipt: String?
    @UIState private var ready = false

    var body: some View {
        VStack(alignment: .leading, spacing: MeetingUI.gap) {
            Text(UI.title).font(.headline)
            Text(UI.hint).font(.callout).foregroundStyle(.secondary)
            if let receipt {
                Text(verbatim: receipt).textSelection(.enabled)
            } else if ready {
                Picker(UI.choose, selection: $destination) {
                    ForEach(Destination.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).disabled(busy)
                switch destination {
                case .document:
                    FocusAppendPanel(model: model, target: target, text: text, busy: $busy, finished: finish)
                case .daily:
                    FocusDailyPanel(model: model, target: target, text: text, busy: $busy, finished: finish)
                }
            } else { Text(UI.stale).foregroundStyle(.secondary) }
            Spacer(minLength: .zero)
            Divider()
            HStack {
                Spacer()
                Button(MeetingUI.close) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
        }
        .padding(MeetingUI.inset)
        .frame(minWidth: UI.minimumWidth, idealWidth: UI.width, minHeight: UI.minimumHeight, idealHeight: UI.height)
        .interactiveDismissDisabled(busy)
        .onAppear {
            do {
                try FocusSendGuard.validate(text)
                try target.validate(model)
                ready = true
            } catch { ready = false }
        }
    }

    private func finish(_ message: String) {
        receipt = message
        busy = false
    }
}
