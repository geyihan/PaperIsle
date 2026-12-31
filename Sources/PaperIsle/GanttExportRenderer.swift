import AppKit
import CoreGraphics
import CoreText
import Foundation
import IsleCore
import SwiftUI

enum GanttExportFormat: String, CaseIterable, Identifiable, Sendable {
    case pdf = "分页 PDF（矢量）"
    case png = "PNG 长图（2×）"
    var id: Self { self }
}

enum GanttExportPaper: String, CaseIterable, Identifiable, Sendable {
    case a4Landscape = "A4 横向"
    case a3Landscape = "A3 横向"
    var id: Self { self }

    var size: CGSize {
        switch self {
        case .a4Landscape: CGSize(width: 842, height: 595)
        case .a3Landscape: CGSize(width: 1_191, height: 842)
        }
    }
}

struct GanttExportOptions: Equatable, Sendable {
    var format: GanttExportFormat = .pdf
    var paper: GanttExportPaper = .a4Landscape
    var colorByProject = true
    var showDependencies = true
    var showSequential = true
    var showBaseline = false
    var showWorkload = true
    var includeScopeHeader = true
}

/// Immutable value snapshot frozen at export time so live edits or closing the
/// sheet cannot corrupt or leak hidden rows into exported files (`P-03`).
struct GanttExportDocument: Sendable {
    let title: String
    let scopeSummary: String
    let periodTitle: String
    let zoomLabel: String
    let exportedAt: Date
    let listing: GanttListing
    let graph: GanttDependencyGraph
    let baselines: [UUID: GanttBaselineMark]
    let workload: [GanttWorkloadModel.DayLoad]
    let capacitySettings: PlanCapacitySettings
    let workloadMode: PlanCapacitySettings.Mode
}

enum GanttExportRenderer {
    static let maxPNGHeightPx: CGFloat = 16_384
    static let pngScale: CGFloat = 2.0
    static let margin: CGFloat = 28
    static let headerHeight: CGFloat = 46
    static let ticksHeight: CGFloat = 34
    static let rowHeight: CGFloat = 30
    static let workloadHeight: CGFloat = 58
    static let footerHeight: CGFloat = 26

    static let emptyError = Problem("当前甘特图没有可导出的可见项目或任务。")
    static let tooManyPages = Problem("导出甘特图超过 \(Policy.maxPages) 页上限，请缩小时间范围或筛选项目。")
    static let tooLarge = Problem("导出文件超出大小限制，请缩小导出范围。")
    static let pngTooTall = Problem("当前行数生成 2× PNG 长图会超过 \(Int(maxPNGHeightPx)) 像素高度限制，请改用分页 PDF。")

    struct PagePlan: Equatable, Sendable {
        let ranges: [Range<Int>]
    }

    static func paginate(lineCount: Int, paper: GanttExportPaper, includeWorkload: Bool) throws -> PagePlan {
        guard lineCount > .zero else { throw emptyError }
        let usable = paper.size.height - margin * 2 - headerHeight - ticksHeight - footerHeight
            - (includeWorkload ? workloadHeight + 8 : 0)
        let rowsPerPage = max(1, Int(floor(usable / rowHeight)))
        var ranges = [Range<Int>]()
        var start = 0
        while start < lineCount {
            let end = min(lineCount, start + rowsPerPage)
            ranges.append(start..<end)
            guard ranges.count <= Policy.maxPages else { throw tooManyPages }
            start = end
        }
        return PagePlan(ranges: ranges)
    }

    static func renderPDF(document: GanttExportDocument, options: GanttExportOptions) throws -> Data {
        try Task.checkCancellation()
        let lines = document.listing.lines
        let plan = try paginate(lineCount: lines.count, paper: options.paper, includeWorkload: options.showWorkload)

        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: options.paper.size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw Problem("无法创建 PDF 绘图上下文。")
        }

        let totalPages = plan.ranges.count
        for (pageIndex, range) in plan.ranges.enumerated() {
            try Task.checkCancellation()
            ctx.beginPDFPage(nil)
            // Flip to top-left origin for straightforward layout math.
            ctx.translateBy(x: 0, y: options.paper.size.height)
            ctx.scaleBy(x: 1, y: -1)
            drawPage(
                in: ctx,
                size: options.paper.size,
                document: document,
                options: options,
                rowRange: range,
                pageNumber: pageIndex + 1,
                totalPages: totalPages
            )
            ctx.endPDFPage()
        }
        ctx.closePDF()

        let bytes = data as Data
        guard bytes.count <= Policy.maxBatchBytes else { throw tooLarge }
        return bytes
    }

    static func renderPNG(document: GanttExportDocument, options: GanttExportOptions) throws -> Data {
        try Task.checkCancellation()
        let lines = document.listing.lines
        guard !lines.isEmpty else { throw emptyError }

        let width: CGFloat = options.paper.size.width
        let totalHeight = margin * 2 + headerHeight + ticksHeight + CGFloat(lines.count) * rowHeight
            + (options.showWorkload ? workloadHeight + 10 : 0) + footerHeight
        guard totalHeight * pngScale <= maxPNGHeightPx else { throw pngTooTall }

        let pxW = Int((width * pngScale).rounded())
        let pxH = Int((totalHeight * pngScale).rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else {
            throw Problem("无法创建 PNG 图像缓冲区。")
        }
        rep.size = CGSize(width: width, height: totalHeight)
        guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
            throw Problem("无法初始化 PNG 绘图上下文。")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let ctx = nsCtx.cgContext
        ctx.translateBy(x: 0, y: totalHeight)
        ctx.scaleBy(x: 1, y: -1)
        drawPage(
            in: ctx,
            size: CGSize(width: width, height: totalHeight),
            document: document,
            options: options,
            rowRange: 0..<lines.count,
            pageNumber: 1,
            totalPages: 1
        )
        NSGraphicsContext.restoreGraphicsState()

        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw Problem("PNG 编码失败。")
        }
        guard png.count <= Policy.maxBatchBytes else { throw tooLarge }
        return png
    }

    private static func drawPage(
        in ctx: CGContext,
        size: CGSize,
        document: GanttExportDocument,
        options: GanttExportOptions,
        rowRange: Range<Int>,
        pageNumber: Int,
        totalPages: Int
    ) {
        // White paper background
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))

        let contentW = size.width - margin * 2
        let leftW = min(240, max(175, contentW * 0.28))
        let plotX = margin + leftW
        let plotW = max(100, contentW - leftW)
        let period = document.listing.period
        let lines = document.listing.lines

        let inkPrimary = CGColor(red: 0.12, green: 0.14, blue: 0.16, alpha: 1)
        let inkSecondary = CGColor(red: 0.42, green: 0.46, blue: 0.50, alpha: 1)
        let edgeColor = CGColor(red: 0.85, green: 0.87, blue: 0.89, alpha: 1)
        let groupFill = CGColor(red: 0.94, green: 0.96, blue: 0.97, alpha: 1)
        let weekendFill = CGColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1)
        let accentColor = CGColor(red: 0.06, green: 0.47, blue: 0.41, alpha: 1)
        let amberColor = CGColor(red: 0.82, green: 0.46, blue: 0.06, alpha: 1)
        let baselineColor = CGColor(red: 0.65, green: 0.68, blue: 0.72, alpha: 0.75)

        // 1. Page header
        let headerY = margin
        drawText(document.title, at: CGPoint(x: margin, y: headerY), width: contentW * 0.65,
                 fontSize: 15, weight: .semibold, color: inkPrimary, in: ctx)
        drawText("\(document.periodTitle) · \(document.zoomLabel)刻度",
                 at: CGPoint(x: margin + contentW * 0.65, y: headerY + 2),
                 width: contentW * 0.35, fontSize: 10, weight: .medium,
                 color: inkSecondary, alignment: .right, in: ctx)
        if options.includeScopeHeader {
            drawText(document.scopeSummary, at: CGPoint(x: margin, y: headerY + 22),
                     width: contentW, fontSize: 9.5, weight: .regular, color: inkSecondary, in: ctx)
        }

        // 2. Date ticks header
        let ticksY = headerY + headerHeight
        ctx.setFillColor(groupFill)
        ctx.fill(CGRect(x: margin, y: ticksY, width: contentW, height: ticksHeight))
        ctx.setStrokeColor(edgeColor)
        ctx.setLineWidth(0.75)
        ctx.stroke(CGRect(x: margin, y: ticksY, width: contentW, height: ticksHeight))
        drawText("项目与任务", at: CGPoint(x: margin + 8, y: ticksY + 10), width: leftW - 16,
                 fontSize: 10, weight: .semibold, color: inkSecondary, in: ctx)

        for tick in period.ticks {
            let tx = plotX + tick.start * plotW
            let tw = max(12, (tick.end - tick.start) * plotW)
            ctx.setStrokeColor(edgeColor)
            ctx.move(to: CGPoint(x: tx, y: ticksY))
            ctx.addLine(to: CGPoint(x: tx, y: ticksY + ticksHeight))
            ctx.strokePath()
            drawText(tick.label, at: CGPoint(x: tx + 2, y: ticksY + 5), width: tw - 4,
                     fontSize: 9, weight: .semibold, color: tick.today ? accentColor : inkPrimary,
                     alignment: .center, in: ctx)
            drawText(tick.detail, at: CGPoint(x: tx + 2, y: ticksY + 18), width: tw - 4,
                     fontSize: 8, weight: .regular, color: inkSecondary,
                     alignment: .center, in: ctx)
        }

        // 3. Task rows grid
        let tableY = ticksY + ticksHeight
        let tableH = CGFloat(rowRange.count) * rowHeight

        // Weekend bands & today line
        for band in period.dayBands {
            let bx = plotX + band.start * plotW
            let bw = (band.end - band.start) * plotW
            if band.weekend && period.zoom == .day {
                ctx.setFillColor(weekendFill)
                ctx.fill(CGRect(x: bx, y: tableY, width: bw, height: tableH))
            }
            if band.today {
                ctx.setFillColor(accentColor.copy(alpha: 0.65) ?? accentColor)
                ctx.fill(CGRect(x: bx + bw * 0.5 - 0.75, y: tableY, width: 1.5, height: tableH))
            }
        }
        for tick in period.ticks {
            let tx = plotX + tick.start * plotW
            ctx.setStrokeColor(edgeColor.copy(alpha: 0.7) ?? edgeColor)
            ctx.setLineWidth(0.5)
            ctx.move(to: CGPoint(x: tx, y: tableY))
            ctx.addLine(to: CGPoint(x: tx, y: tableY + tableH))
            ctx.strokePath()
        }

        // Map visible row index on this page for dependency routing
        var rowPosByID = [UUID: (pageRow: Int, globalIndex: Int, span: GanttScheduleSpan)]()

        for (localIdx, globalIdx) in rowRange.enumerated() {
            let y = tableY + CGFloat(localIdx) * rowHeight
            let line = lines[globalIdx]

            switch line {
            case .project(let project, _):
                ctx.setFillColor(groupFill)
                ctx.fill(CGRect(x: margin, y: y, width: contentW, height: rowHeight))
                drawText(project.title, at: CGPoint(x: margin + 8, y: y + 8), width: leftW - 56,
                         fontSize: 10, weight: .semibold, color: inkPrimary, in: ctx)
                drawText(GanttUI.fraction(project.finished, project.total),
                         at: CGPoint(x: margin + leftW - 44, y: y + 8), width: 38,
                         fontSize: 9, weight: .medium, color: inkSecondary, alignment: .right, in: ctx)
                if let start = project.summaryStart, let end = project.summaryEnd,
                   let span = period.span(from: start, to: end) {
                    let bx = plotX + span.lowerBound * plotW
                    let bw = max(4, (span.upperBound - span.lowerBound) * plotW)
                    ctx.setFillColor(CGColor(red: 0.25, green: 0.36, blue: 0.42, alpha: 0.85))
                    ctx.fill(CGRect(x: bx, y: y + rowHeight * 0.5 - 2.5, width: bw, height: 5))
                }
                if let pDue = project.dueDate, let pos = period.position(of: pDue) {
                    let cx = plotX + pos * plotW
                    drawDiamond(center: CGPoint(x: cx, y: y + rowHeight * 0.5), radius: 5,
                                color: project.exceedsProjectDue ? amberColor : inkPrimary, in: ctx)
                }

            case .task(let row, _):
                let indent = CGFloat(min(row.depth, 4)) * 10
                drawText(row.item.title, at: CGPoint(x: margin + 12 + indent, y: y + 8),
                         width: leftW - 18 - indent, fontSize: 9.5, weight: .regular, color: inkPrimary, in: ctx)

                let tone = projectCGColor(for: row, byProject: options.colorByProject)
                if let span = row.scheduleSpan {
                    rowPosByID[row.id] = (localIdx, globalIdx, span)
                    if span.isMilestone, let pos = period.position(of: span.startDay) {
                        let cx = plotX + pos * plotW
                        drawDiamond(center: CGPoint(x: cx, y: y + rowHeight * 0.5), radius: 6, color: tone, in: ctx)
                    } else if !span.conflict,
                              let bar = GanttBlock(period: period, size: CGSize(width: plotW, height: rowHeight),
                                                   planned: span.startDay, deadline: span.estimatedEnd) {
                        let rect = CGRect(x: plotX + bar.rect.minX, y: y + 6,
                                          width: max(4, bar.rect.width), height: rowHeight - 13)
                        let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
                        ctx.setFillColor(tone)
                        ctx.addPath(path)
                        ctx.fillPath()

                        if row.effectiveHasBuffer, let dueDay = row.effectiveDueDay, let dPos = period.position(of: dueDay) {
                            let dx = plotX + dPos * plotW
                            ctx.saveGState()
                            ctx.setStrokeColor(inkSecondary)
                            ctx.setLineWidth(1)
                            ctx.setLineDash(phase: 0, lengths: [3, 2])
                            ctx.move(to: CGPoint(x: rect.maxX + 2, y: rect.midY))
                            ctx.addLine(to: CGPoint(x: dx - 5, y: rect.midY))
                            ctx.strokePath()
                            ctx.restoreGState()
                            drawDiamond(center: CGPoint(x: dx, y: rect.midY), radius: 4.5, color: tone, in: ctx)
                        } else if row.effectiveOverrunsDue, let dueDay = row.effectiveDueDay, let dPos = period.position(of: dueDay) {
                            let dx = plotX + dPos * plotW
                            drawDiamond(center: CGPoint(x: dx, y: rect.midY), radius: 4.5, color: amberColor, in: ctx)
                        } else if let dueDay = row.effectiveDueDay, let dPos = period.position(of: dueDay) {
                            let dx = plotX + dPos * plotW
                            drawDiamond(center: CGPoint(x: dx, y: rect.midY), radius: 4.5, color: tone, in: ctx)
                        }
                    }
                }
                if options.showBaseline, let base = document.baselines[row.id],
                   let baseBlock = GanttBlock(period: period, size: CGSize(width: plotW, height: rowHeight),
                                              planned: base.startDay, deadline: base.endDay) {
                    let bRect = CGRect(x: plotX + baseBlock.rect.minX, y: y + rowHeight - 6,
                                       width: max(4, baseBlock.rect.width), height: 3.5)
                    ctx.setFillColor(baselineColor)
                    ctx.fill(bRect)
                }
            }

            ctx.setStrokeColor(edgeColor.copy(alpha: 0.7) ?? edgeColor)
            ctx.setLineWidth(0.5)
            ctx.move(to: CGPoint(x: margin, y: y + rowHeight))
            ctx.addLine(to: CGPoint(x: margin + contentW, y: y + rowHeight))
            ctx.strokePath()
        }

        // 4. Dependency arrows (including cross-page continuation markers)
        if options.showDependencies {
            var globalIndexByID = [UUID: (index: Int, span: GanttScheduleSpan)]()
            for (idx, line) in lines.enumerated() {
                if case .task(let row, _) = line, let span = row.scheduleSpan, !span.conflict {
                    globalIndexByID[row.id] = (idx, span)
                }
            }
            for edge in document.graph.edges {
                if edge.origin == .omniSequential && !options.showSequential { continue }
                guard let pred = globalIndexByID[edge.predecessorID],
                      let succ = globalIndexByID[edge.successorID] else { continue }
                let predOnPage = rowPosByID[edge.predecessorID]
                let succOnPage = rowPosByID[edge.successorID]
                guard predOnPage != nil || succOnPage != nil else { continue }
                guard let pBar = GanttBlock(period: period, size: CGSize(width: plotW, height: rowHeight),
                                            planned: pred.span.startDay, deadline: pred.span.estimatedEnd),
                      let sBar = GanttBlock(period: period, size: CGSize(width: plotW, height: rowHeight),
                                            planned: succ.span.startDay, deadline: succ.span.estimatedEnd) else { continue }
                let fromX = plotX + pBar.rect.maxX
                let toX = plotX + sBar.rect.minX
                let violated = PlanPolicy.calendar.compare(pred.span.estimatedEnd, to: succ.span.startDay, toGranularity: .day) != .orderedAscending
                let arrowColor = violated ? amberColor : inkSecondary

                if let p = predOnPage, let s = succOnPage {
                    let fromY = tableY + CGFloat(p.pageRow) * rowHeight + rowHeight * 0.5
                    let toY = tableY + CGFloat(s.pageRow) * rowHeight + rowHeight * 0.5
                    let path = GanttDependencyOverlayView.orthogonalPath(
                        from: CGPoint(x: fromX, y: fromY), to: CGPoint(x: toX, y: toY), rowHeight: rowHeight
                    )
                    ctx.setStrokeColor(arrowColor)
                    ctx.setLineWidth(violated ? 1.2 : 0.85)
                    ctx.addPath(path)
                    ctx.strokePath()
                } else if let p = predOnPage {
                    // Leaves bottom of page -> continuation marker ↓ 接下页
                    let fromY = tableY + CGFloat(p.pageRow) * rowHeight + rowHeight * 0.5
                    let exitY = tableY + tableH - 2
                    ctx.setStrokeColor(arrowColor)
                    ctx.setLineWidth(0.85)
                    ctx.move(to: CGPoint(x: fromX, y: fromY))
                    ctx.addLine(to: CGPoint(x: fromX + 6, y: fromY))
                    ctx.addLine(to: CGPoint(x: fromX + 6, y: exitY))
                    ctx.strokePath()
                    drawText("↓ 接下页", at: CGPoint(x: fromX + 8, y: exitY - 10), width: 48,
                             fontSize: 7.5, weight: .medium, color: arrowColor, in: ctx)
                } else if let s = succOnPage {
                    // Enters top of page -> continuation marker ↑ 承上页
                    let toY = tableY + CGFloat(s.pageRow) * rowHeight + rowHeight * 0.5
                    let entryY = tableY + 2
                    ctx.setStrokeColor(arrowColor)
                    ctx.setLineWidth(0.85)
                    ctx.move(to: CGPoint(x: toX - 6, y: entryY))
                    ctx.addLine(to: CGPoint(x: toX - 6, y: toY))
                    ctx.addLine(to: CGPoint(x: toX, y: toY))
                    ctx.strokePath()
                    drawText("↑ 承上页", at: CGPoint(x: max(plotX, toX - 54), y: entryY + 1), width: 48,
                             fontSize: 7.5, weight: .medium, color: arrowColor, alignment: .right, in: ctx)
                }
            }
        }

        // Table outer border & divider
        ctx.setStrokeColor(edgeColor)
        ctx.setLineWidth(0.75)
        ctx.stroke(CGRect(x: margin, y: tableY, width: contentW, height: tableH))
        ctx.move(to: CGPoint(x: plotX, y: ticksY))
        ctx.addLine(to: CGPoint(x: plotX, y: tableY + tableH))
        ctx.strokePath()

        // 5. Optional vector workload histogram aligned to dayBands
        if options.showWorkload && !document.workload.isEmpty {
            let stripY = tableY + tableH + 8
            ctx.setStrokeColor(edgeColor)
            ctx.stroke(CGRect(x: margin, y: stripY, width: contentW, height: workloadHeight))
            drawText("每日负荷（\(document.workloadMode.rawValue)）", at: CGPoint(x: margin + 8, y: stripY + 22),
                     width: leftW - 16, fontSize: 9, weight: .medium, color: inkSecondary, in: ctx)
            let limit = document.workloadMode == .hours
                ? max(1, document.capacitySettings.dailyWorkMinutes)
                : max(1, document.capacitySettings.dailyCountLimit)
            let peak = max(limit, document.workload.map { document.workloadMode == .hours ? $0.minutes : $0.count }.max() ?? 1)
            let chartH = workloadHeight - 16
            let limitLineY = stripY + 8 + chartH * (1.0 - CGFloat(limit) / CGFloat(peak))
            ctx.saveGState()
            ctx.setStrokeColor(inkSecondary)
            ctx.setLineWidth(0.75)
            ctx.setLineDash(phase: 0, lengths: [3, 2])
            ctx.move(to: CGPoint(x: plotX, y: limitLineY))
            ctx.addLine(to: CGPoint(x: plotX + plotW, y: limitLineY))
            ctx.strokePath()
            ctx.restoreGState()

            for (idx, band) in period.dayBands.enumerated() where document.workload.indices.contains(idx) {
                let load = document.workload[idx]
                let metric = document.workloadMode == .hours ? load.minutes : load.count
                guard metric > 0 else { continue }
                let bx = plotX + band.start * plotW
                let bw = max(2, (band.end - band.start) * plotW)
                let barW = max(2, min(14, bw - 3))
                let barH = max(2, chartH * CGFloat(metric) / CGFloat(peak))
                ctx.setFillColor(load.isOverloaded(mode: document.workloadMode) ? amberColor : accentColor)
                ctx.fill(CGRect(x: bx + (bw - barW) * 0.5, y: stripY + 8 + chartH - barH, width: barW, height: barH))
            }
        }

        // 6. Footer (legend + page number + export date)
        let footerY = size.height - margin - footerHeight + 8
        drawText("图例：工期条 · 虚线缓冲余量 · ◆ 截止/里程碑", at: CGPoint(x: margin, y: footerY),
                 width: contentW * 0.6, fontSize: 8.5, weight: .regular, color: inkSecondary, in: ctx)
        let pageText = "第 \(pageNumber)/\(totalPages) 页 · 导出于 \(PlanReport.Format.date(document.exportedAt))"
        drawText(pageText, at: CGPoint(x: margin + contentW * 0.6, y: footerY),
                 width: contentW * 0.4, fontSize: 8.5, weight: .regular, color: inkSecondary,
                 alignment: .right, in: ctx)
    }

    private static func projectCGColor(for row: GanttProjection.Row, byProject: Bool) -> CGColor {
        guard byProject else { return CGColor(red: 0.06, green: 0.47, blue: 0.41, alpha: 1) }
        let palette: [(CGFloat, CGFloat, CGFloat)] = [
            (0.46, 0.32, 0.76), (0.20, 0.44, 0.32), (0.70, 0.27, 0.41),
            (0.13, 0.43, 0.60), (0.65, 0.31, 0.13), (0.06, 0.47, 0.41)
        ]
        let key = GanttProjection.projectKey(for: row.item)
        let hash = key.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        let (r, g, b) = palette[Int(hash) % palette.count]
        return CGColor(red: r, green: g, blue: b, alpha: 1)
    }

    private static func drawDiamond(center: CGPoint, radius: CGFloat, color: CGColor, in ctx: CGContext) {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: center.x, y: center.y - radius))
        p.addLine(to: CGPoint(x: center.x + radius, y: center.y))
        p.addLine(to: CGPoint(x: center.x, y: center.y + radius))
        p.addLine(to: CGPoint(x: center.x - radius, y: center.y))
        p.closeSubpath()
        ctx.setFillColor(color)
        ctx.addPath(p)
        ctx.fillPath()
    }

    private static func drawText(
        _ string: String,
        at origin: CGPoint,
        width: CGFloat,
        fontSize: CGFloat,
        weight: NSFont.Weight,
        color: CGColor,
        alignment: NSTextAlignment = .left,
        in ctx: CGContext
    ) {
        guard width > 2, !string.isEmpty else { return }
        let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        let attr = NSAttributedString(string: string, attributes: [
            .font: font,
            .foregroundColor: NSColor(cgColor: color) ?? NSColor.labelColor,
            .paragraphStyle: paragraph
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let truncated = CTLineCreateTruncatedLine(line, Double(width), .end, nil) ?? line
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(truncated, &ascent, &descent, &leading))
        let x: CGFloat
        switch alignment {
        case .right: x = origin.x + max(0, width - textWidth)
        case .center: x = origin.x + max(0, (width - textWidth) * 0.5)
        default: x = origin.x
        }
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: origin.y + ascent)
        CTLineDraw(truncated, ctx)
        ctx.restoreGState()
    }
}
