import AppKit
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@Suite("报告界面和大项目")
struct ReportRegressionTests {
    private enum Sample {
        static let name = "交付"
        static let id = "trial"
        static let narrow: CGFloat = 340
        static let height: CGFloat = 420
        static let actual = 20, estimate = 60
    }

    private func fixture(count: Int) throws -> (ReportContext, ProjectDelivery) {
        let now = Date.now
        let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: now),
                                    filter: .init(project: .project(Sample.id)))
        let project = PlanFacet(id: Sample.id, path: [Sample.name])
        let tasks = (0..<count).map { offset in
            PlanItem(title: Sample.name + String(offset), origin: .omniFocus, status: .done, completed: now,
                     project: project, remoteID: String(offset), estimatedMinutes: Sample.estimate, actualMinutes: Sample.actual)
        }
        let catalog = OmniCatalog(folders: [], projects: [.init(id: project.id, name: Sample.name, folderID: nil)],
                                  taskIDs: tasks.compactMap(\.remoteID), parents: [:])
        return (context, try ProjectDelivery(context: context, catalog: catalog, items: tasks, now: now))
    }

    @Test func maximumProjectAndBoundedMarkdown() throws {
        let (context, page) = try fixture(count: PlanPolicy.maxRemote)
        #expect(page.totals.completed == PlanPolicy.maxRemote)
        #expect(page.totals.actualMinutes == PlanPolicy.maxRemote * Sample.actual)
        var draft = DeliveryDraft()
        draft.selection.records = Set(page.records.map(\.id))
        #expect(throws: Problem.self) { try page.report(draft, asOf: context.date) }
        draft.selection.records = Set(page.records.prefix(2).map(\.id))
        let output = try page.report(draft, asOf: context.date)
        #expect(output.markdown.contains(page.records[1].title))
        #expect(!output.markdown.contains(page.records[2].title))
    }

    @Test @MainActor func narrowLightAndDarkComponents() throws {
        let (context, page) = try fixture(count: 3)
        let entry = ReportArchive.Listing(id: UUID(), revision: .init(id: UUID(), digest: Data()), context: context, saved: .now, versions: 3)
        let row = HistoryComparison.Line(id: 0, kind: .added, content: "核对👨‍👩‍👧‍👦 123 分钟")
        for mode in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: VStack {
                DeliveryMetrics(page: page)
                ReportDiffRow(line: row, counterpart: "核对👨‍👧 53 分钟")
                ReportDraftList(entries: [entry], unreadable: 1, open: { _ in }, remove: { _ in }, close: {})
            }.environment(\.colorScheme, mode).frame(width: Sample.narrow))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width == Sample.narrow)
            #expect(host.fittingSize.height > .zero && host.fittingSize.height.isFinite)
            let selection = NSHostingView(rootView: DeliverySelection(page: page, draft: .constant(.init()))
                .environment(\.colorScheme, mode).frame(width: Sample.narrow, height: Sample.height))
            selection.layoutSubtreeIfNeeded()
            #expect(selection.fittingSize == CGSize(width: Sample.narrow, height: Sample.height))
        }
    }
}
