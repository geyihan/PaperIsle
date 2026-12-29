import AppKit
import SwiftUI
import IsleCore
import OSLog

/// Reserve the inspector at every window width. Only the left pane scrolls
/// horizontally when a full week no longer fits beside it.
struct PlannerSplit: Equatable {
    let viewportWidth: CGFloat
    let contentWidth: CGFloat
    var scrolls: Bool { contentWidth > viewportWidth }

    /// Start a narrow week on a column boundary, without cutting a task title in half.
    var weekWidth: CGFloat {
        let canvas = contentWidth - PlannerLayout.margin * 2
        guard scrolls else { return canvas }
        let available = max(.zero, viewportWidth - PlannerLayout.margin * 2)
        let count = CGFloat(PlanPolicy.weekDays)
        let visible = max(1, (available / (canvas / count)).rounded(.down))
        return max(canvas, available * count / visible)
    }

    init(width: CGFloat, inspecting: Bool, calendar: Bool) {
        let minimum = calendar ? PlannerLayout.weekSummaryMinimum + PlannerLayout.margin * 2 : PlannerLayout.min.width
        let available = width.isFinite ? max(.zero, width) : PlannerLayout.min.width
        viewportWidth = max(.zero, available - (inspecting ? PlannerLayout.inspectorWidth : .zero))
        contentWidth = max(viewportWidth, minimum)
    }
}

/// Keep a single SwiftUI identity for the board, projects and calendar when
/// opening the inspector. Changing branches would discard search and undo.
struct PlannerWorkPane<Content: View>: View {
    let split: PlannerSplit
    let content: Content

    var body: some View {
        // Disabling scrolling via the environment also disables nested lists.
        ScrollView(split.scrolls ? .horizontal : []) {
            content.frame(width: split.contentWidth).frame(maxHeight: .infinity)
        }
        .padding(.trailing, split.scrolls ? PlannerLayout.margin : .zero)
    }
}

enum PlannerLayout {
    enum Work {
        static let title = "工作范围", active = "已限定工作范围"
        static let icon = "line.3.horizontal.decrease.circle"
        static let selectedIcon = "line.3.horizontal.decrease.circle.fill"
        static let hint = "按文件夹和项目限定计划、进度与工作报告。保留原任务与整周快照。"
        static let undo = "撤销工作范围修改", undoIcon = "arrow.uturn.backward"
        static let saved = "范围已更新", restored = "范围已还原"
        static let clearNotice = "工作范围设置会保留，目录不可用时可在「工作范围」移除失效的文件夹。"
    }
    static let base = CGSize(width: 1_078, height: 656)
    static let min = CGSize(width: 840, height: 504)
    static let max = CGSize(width: 1_500, height: 910)
    static let dayRailThreshold: CGFloat = 940
    static let margin: CGFloat = 18
    static let topHeight: CGFloat = 60
    static let footer: CGFloat = 38
    static let gap: CGFloat = 12
    static let stripHeight: CGFloat = 30
    static let inspectorWidth: CGFloat = 350
    static let weekSummaryMinimum: CGFloat = 680
    static let compactFilters = "更多筛选与显示设置"
    static let labelSettings = "标签显示设置"
    static func stripInset(plain: Bool) -> CGFloat { plain ? MistLayout.verticalInset : gap }
    static let pickerWidth: CGFloat = 272
    static let compactPicker: CGFloat = 248
    static let compactChooserIcon = "ellipsis.circle"
    static let dateSeparator = "/", rangeSeparator = " – "
    static let previousDay = -1
    static let periodScale = 0.85
    static let periodLines = 2
    static let filterWidth: CGFloat = 100
    static let pillLabelWidth: CGFloat = 62
    static let projectLabelWidth: CGFloat = 275
    static let projectDisplayHelp = "更改筛选和任务上的项目名称，保留当前选择。自动模式在重名时补充上级路径。"
    static let unionHint = " · 多选取并集"
    static let tagChooser = "全部标签"
    static let moreGroups = "更多"
    static let tagChooserHelp = "按名称或完整路径查找标签，包括当前范围内没有任务的标签。"
    static let compactLabelLength = 5
    static let editorHeight: CGFloat = 504
    static let fieldWidth: CGFloat = 72
    static let statValue: CGFloat = 25
    static let previewLimit = 5
    static let workArea: CGFloat = 990
    static let filterLimit = 150
    enum Plain {
        static let title: CGFloat = 22
        static let compactTitle: CGFloat = 19
        static let periodScale = 0.82
        static let filterSpacing: CGFloat = 8
        static let countTint = 0.8
    }
    static let cancel = "取消"
    static let weekCenter = "周复盘…"
    static let weekHelp = "查看整周快照、跟进任务、安排下周和查看历史统计"
    static let weekSymbol = "calendar.badge.clock"
    static let report = "生成报告…"
    static let reportHint = "预览当前筛选范围，复制 Markdown、另存为文件或转为笔记"
    static let emptyReport = "当前范围没有可生成报告的任务"
    static let reportIcon = "doc.text"
    static let noteUnavailable = "个人知识库暂不可用，未创建笔记。"
    static let upgrade = "首次写入新版排期或同步扩展信息时会保留旧计划备份。升级后的计划需用纸屿 0.62.0 或更高版本打开。"
    static let refreshNotice = "读取默认数据库的文件夹、项目、全部任务和标签，含层级、日期、状态、项目回顾和可用的自定义透视目录。在本机保存明文副本。此次读取不含备注或附件。最多 \(PlanPolicy.maxRemote) 项任务。外部计划日变化时更新本机排期。"
    static let clearNotice = "将停止自动刷新，移除本机项目目录、常用文件夹筛选、项目与文档的关联、外部任务副本及其排期、改期历史、实际用时、进展记录、备注和周快照条目。等待与跟进记录和所有项目知识档案快照也会清除。周统计随之更新。结案笔记、手写复盘、原始任务、任务与文档的本机关联和其他计划保留。"
    enum Cleanup {
        static let copyMenu = "清除 OmniFocus 计划副本…", historyMenu = "清理 OmniFocus 本机历史…"
        static let copyTitle = "清除 OmniFocus 计划副本？", historyTitle = "清理 OmniFocus 本机历史？"
        static let copyAction = "清除副本", historyAction = "清理历史"
        static let historyNotice = "仅清理本机剩余的等待与跟进记录和所有项目知识档案快照。保留本机计划、周复盘、结案笔记和任务关联，不读取或修改 OmniFocus。"
        static let copyDone = "已清除本机 OmniFocus 计划副本。"
        static let historyDone = "本机等待与跟进记录和项目档案快照已清理。"
        static let incomplete = "部分等待与跟进记录或项目档案快照未能清除。请核对本机存储后，在「计划数据管理」中选择「\(historyMenu)」重试。"
    }
    static let linked = "已在本机关联文档。", unlinked = "已解除本机关联。"
    static let projectTitle = "OmniFocus 项目"
    static let projects = "项目"
    static let projectIcon = "folder"
    static let back = "返回日历"
    static let backIcon = "chevron.left"
    static let empty = "按日期新建，或从文档加入计划。"
    static let morning = "早规划", evening = "收尾与日报…"
    static let morningIcon = "sunrise", eveningIcon = "moon.stars"
    static let unfinished = "未完成"
    static let unfinishedHelp = "只看当前范围内未开始和进行中的任务，包含临时任务。再次点击恢复。"
    static let unfinishedHint = "只看未完成 · 进度、负荷和报告仍按原范围统计"
    static let noUnfinished = "当前范围没有未完成任务"
    static let compactHint = "完成率不含取消项和计划外任务"
    static let calendarHint = compactHint + " · 多选按任务去重"
    static let showCancelled = "显示已取消任务"
    static let hideCancelled = "隐藏已取消任务"
    static let cancellationHelp = "只切换当前计划窗口的显示范围。取消项不计入完成率，复盘始终保留取消记录。"
    static func revealCancelled(_ count: Int) -> String { "显示已取消任务（\(count)）" }
    static let projectHint = "选择文件夹汇总项目，选择项目关联文档。"
    static let read = "读取 OmniFocus", refresh = "刷新 OmniFocus"
    static let refreshPaused = "自动刷新已暂停。"
    static let automaticSymbol = "clock.arrow.circlepath"
    static let calendar = PlanPolicy.calendar

    @MainActor static var size: CGSize {
        guard let rect = NSApp?.keyWindow?.contentView?.bounds, rect.width >= Desktop.minSize.width else { return base }
        return CGSize(width: Swift.min(max.width, Swift.max(min.width, rect.width - margin * 2)),
                      height: Swift.min(max.height, Swift.max(min.height, rect.height - topHeight)))
    }
}

/// Measure only the leading shortcuts. The chooser must still fit when
/// selected projects, tags or libraries move out of the visible prefix.
enum PlanProjectStrip {
    static func chooserTitle(_ title: String, hidden: Int) -> String {
        hidden > .zero ? "\(title) · \(hidden)" : "\(title)…"
    }

    static func labelWidth(_ text: String, group: PlanGroup) -> CGFloat? {
        if group == .project { return PlannerLayout.projectLabelWidth }
        return text.count > PlannerLayout.compactLabelLength ? PlannerLayout.pillLabelWidth : nil
    }

    static func limit(for buckets: [PlanBucket], selected: Set<String>, width: CGFloat,
                      spacing: CGFloat, plain: Bool, group: PlanGroup = .project, showTags: Bool = false) -> Int {
        guard width.isFinite, width > .zero, spacing.isFinite, spacing >= .zero,
              !buckets.isEmpty else { return .zero }
        let body = NSFont.preferredFont(forTextStyle: .body)
        let label = plain ? body : NSFont.preferredFont(forTextStyle: .callout)
        let caption = NSFont.preferredFont(forTextStyle: .caption1)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: caption.pointSize, weight: .regular)
        func measure(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        var used = CGFloat.zero
        var hidden = selected.count
        var fitting = 0
        for (index, bucket) in buckets.prefix(PlannerLayout.previewLimit).enumerated() {
            if index > .zero { used += spacing }
            used += MistLayout.interval * 2 + MistLayout.verticalInset
            if bucket.pinned { used += label.pointSize + MistLayout.verticalInset }
            let cap = labelWidth(bucket.label, group: group) ?? .infinity
            used += min(cap, measure(bucket.label, label)) + measure(String(bucket.count), digits)
            if used > width { break }
            if selected.contains(bucket.id) { hidden -= 1 }
            let count = index + 1
            let title = showTags ? PlannerLayout.tagChooser : PlannerLayout.moreGroups
            let more = showTags || count < buckets.count
                ? spacing + measure(chooserTitle(title, hidden: hidden), body) : .zero
            if used + more <= width { fitting = count }
        }
        return fitting
    }
}
