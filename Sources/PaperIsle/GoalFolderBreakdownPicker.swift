import AppKit
import SwiftUI
import IsleCore
import IslePlanning

struct GoalFolderBreakdownPicker: View {
    private enum Copy {
        static let title = "从文件夹拆分目标", notice = "仅读取一级子文件夹名称在本地创建计划项，不会写入或修改文件。"
        static let choose = "选择文件夹…", distribute = "均分到剩余周", project = "目标项目", noProject = "未指定"
        static let excludedTag = "已存在", empty = "请选择本地文件夹以读取一级子文件夹。", scanning = "正在读取子文件夹…"
        static let scanFailed = "读取子文件夹失败，请重试。", cancel = "取消", accept = "确认创建"
        static let invalidWeeks = "当前周期周范围无效。"
        static func week(_ value: Int) -> String { "第 \(value) 周" }
        static func selectionCount(selected: Int, total: Int) -> String { "已选 \(selected) / \(total) 项" }
    }
    private enum Layout { static let spacing: CGFloat = 12, width: CGFloat = 520, height: CGFloat = 420, weekWidth: CGFloat = 96 }

    let excluded: Set<String>
    let startWeek: Int
    let lastWeek: Int
    let projects: [PlanFacet]
    let onAccept: ([GoalFolderBreakdownRow], String?) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @UIState private var rows: [GoalFolderBreakdownRow] = []
    @UIState private var projectID: String?; @UIState private var status: String?
    @UIState private var folderName = ""; @UIState private var isScanning = false
    @UIState private var scanToken = 0; @UIState private var scanTask: Task<Void, Never>?

    private var policyRange: ClosedRange<Int> {
        let bounds = GoalCyclePolicy.executionWeeksRange
        let lo = bounds.first ?? 1
        return lo...max(lo, bounds.last ?? lo)
    }
    private var hasValidWeekBounds: Bool {
        policyRange.contains(lastWeek) && policyRange.contains(startWeek) && startWeek <= lastWeek
    }
    private var weekRange: ClosedRange<Int> {
        policyRange.lowerBound...min(max(lastWeek, policyRange.lowerBound), policyRange.upperBound)
    }
    private var targetRange: ClosedRange<Int> {
        let lo = min(max(startWeek, weekRange.lowerBound), weekRange.upperBound)
        return lo...weekRange.upperBound
    }
    private var selectedRows: [GoalFolderBreakdownRow] { rows.filter(\.selected) }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.spacing) {
            Text(Copy.title).font(.headline)
            Text(Copy.notice).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(Copy.choose, action: pickFolder).disabled(isScanning || !hasValidWeekBounds)
                if !folderName.isEmpty { Text(folderName).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
                Spacer()
                Button(Copy.distribute) {
                    guard hasValidWeekBounds else { return }
                    GoalFolderBreakdownRow.distribute(&rows, start: targetRange.lowerBound, end: targetRange.upperBound)
                }.disabled(selectedRows.isEmpty || isScanning || !hasValidWeekBounds)
            }
            Picker(Copy.project, selection: $projectID) {
                Text(Copy.noProject).tag(String?.none)
                ForEach(projects, id: \.id) { Text($0.fullName).tag(Optional($0.id)) }
            }.disabled(!hasValidWeekBounds)
            if isScanning { ProgressView(Copy.scanning).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if rows.isEmpty { Text(Copy.empty).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                List($rows) { $row in
                    HStack {
                        Toggle(row.title, isOn: $row.selected).disabled(!hasValidWeekBounds)
                        if excluded.contains(row.title) { Text(Copy.excludedTag).font(.caption2).foregroundStyle(.secondary) }
                        Spacer()
                        Picker("", selection: $row.week) { ForEach(weekRange, id: \.self) { Text(Copy.week($0)).tag($0) } }
                            .labelsHidden().frame(width: Layout.weekWidth).disabled(!row.selected || !hasValidWeekBounds)
                    }
                }
            }
            if let message = hasValidWeekBounds ? status : Copy.invalidWeeks {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Text(Copy.selectionCount(selected: selectedRows.count, total: rows.count))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(Copy.cancel) { scanTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(Copy.accept) {
                    let chosen = selectedRows; guard hasValidWeekBounds, !chosen.isEmpty else { return }
                    do { try onAccept(chosen, projectID); dismiss() } catch { status = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(selectedRows.isEmpty || isScanning || !hasValidWeekBounds)
            }
        }
        .padding(PlannerLayout.margin).frame(minWidth: Layout.width, minHeight: Layout.height).mistSheet()
        .onDisappear { scanTask?.cancel() }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false; panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        scanTask?.cancel(); scanToken &+= 1
        let token = scanToken, excluded = excluded, week = targetRange.lowerBound
        folderName = url.lastPathComponent; status = nil; isScanning = true
        scanTask = Task { @MainActor in
            let work = Task.detached(priority: .userInitiated) { try GoalFolderBreakdownRow.scan(url, excluding: excluded, week: week) }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard !Task.isCancelled, token == scanToken else { return }
            isScanning = false
            if case .success(let items) = result { rows = items }
            else if case .failure(let error) = result { rows = []; status = (error as? Problem)?.localizedDescription ?? Copy.scanFailed }
        }
    }
}
