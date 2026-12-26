import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图矢量 PDF 与 2× PNG 导出分页与安全边界")
struct GanttExportTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    @Test("A4/A3 整行分页不劈行，矢量 PDF 与 PNG 头合法，隐藏项目绝不进入导出快照")
    func pdfPngAndHiddenIsolation() throws {
        let pVisible = OmniCatalog.Project(id: "p_vis", name: "公开交付", folderID: nil)
        let pSecret = OmniCatalog.Project(id: "p_sec", name: "保密项目", folderID: nil)
        let fVis = PlanFacet(id: "p_vis", path: ["公开交付"])
        let fSec = PlanFacet(id: "p_sec", path: ["保密项目"])

        var items = [PlanItem]()
        for i in 1...25 {
            items.append(PlanItem(title: "公开任务 \(i)", planned: try day(i % 5),
                                  due: try day((i % 5) + 2), project: fVis, durationDays: 2))
        }
        items.append(PlanItem(title: "保密核心任务", planned: monday, project: fSec))

        let catalog = OmniCatalog(folders: [], projects: [pVisible, pSecret], taskIDs: [], parents: [:])
        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        let projection = try GanttProjection.make(
            items: items, catalog: catalog, preferences: .init(),
            filter: PlanFilter(focus: monday), interval: period.interval, now: monday
        )
        let visibility = GanttVisibility(hidden: ["p_sec"], hideCompleted: false)
        let listing = try GanttListing(period: period, projection: projection, selection: .init(), visibility: visibility)

        // Hidden project must NEVER appear in frozen listing lines.
        let exportedTitles = listing.lines.map { line -> String in
            switch line {
            case .project(let p, _): p.title
            case .task(let r, _): r.item.title
            }
        }
        #expect(!exportedTitles.contains("保密项目"))
        #expect(!exportedTitles.contains("保密核心任务"))

        // Multi-page PDF with cross-page dependency arrow.
        let dep = PlanDependency(predecessorID: items[0].id, successorID: items[24].id)
        let graph = GanttDependencyGraph(items: items, catalog: catalog, explicit: [dep])
        let loads = GanttWorkloadModel.compute(listing: listing, catalog: catalog, settings: .init(), calendar: calendar)
        let doc = GanttExportDocument(
            title: "纸屿甘特图", scopeSummary: "公开交付", periodTitle: period.title,
            zoomLabel: period.zoom.rawValue, exportedAt: monday, listing: listing,
            graph: graph, baselines: [:], workload: loads, capacitySettings: .init(), workloadMode: .hours
        )

        let a4Plan = try GanttExportRenderer.paginate(lineCount: listing.lines.count, paper: .a4Landscape, includeWorkload: true)
        let a3Plan = try GanttExportRenderer.paginate(lineCount: listing.lines.count, paper: .a3Landscape, includeWorkload: true)
        #expect(a4Plan.ranges.count >= 2)
        #expect(a3Plan.ranges.count <= a4Plan.ranges.count)
        #expect(a4Plan.ranges.flatMap { Array($0) } == Array(0..<listing.lines.count))

        let pdf = try GanttExportRenderer.renderPDF(document: doc, options: GanttExportOptions(format: .pdf, paper: .a4Landscape))
        #expect(pdf.starts(with: Data("%PDF-".utf8)))
        #expect(pdf.count > 1_000 && pdf.count <= Policy.maxBatchBytes)

        let png = try GanttExportRenderer.renderPNG(document: doc, options: GanttExportOptions(format: .png, paper: .a4Landscape))
        #expect(png.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))

        // Excessively tall PNG must fail cleanly with pngTooTall instead of OOMing.
        #expect(throws: Problem.self) {
            _ = try GanttExportRenderer.paginate(lineCount: 100_000, paper: .a4Landscape, includeWorkload: true)
        }
    }
}
