import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("SOP 只读对照表", .serialized)
struct SOPDifferenceViewTests {
    private typealias UI = SOPDifferenceView.UI
    private typealias TableView = SOPDifferenceView.Comparison
    private typealias Row = SOPDifference.Row
    private enum Sample {
        static let narrow = CGSize(width: 430, height: 230)
        static let wide = CGSize(width: 578, height: 360)
        static let statuses: [SOPDifference.Status] = [
            .unchanged, .added, .sourceChanged, .externalChanged, .conflict,
            .completion, .missing, .removed, .ambiguous, .skipped
        ]
        static let title = String(repeating: "题", count: PlanPolicy.maxTitle)
        static let remote = "privateRemote"
    }

    private func render(_ content: some View, size: CGSize, scheme: ColorScheme) {
        _ = NSApplication.shared
        let view = content.environment(\.colorScheme, scheme).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize == size)
    }

    @Test func previewRendersWithoutChangingPlanOrJournal() async throws {
        try await SOPFixture.run { model, entry in
            let journal = SOPJournal(home: model.files.home)
            let baseline = try journal.read(), version = model.plans.generation
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let catalog = try #require(model.plans.catalog)
            let result = try SOPDifference(preview: preview, project: SOPFixture.project, binding: nil,
                                           items: model.plans.items, catalog: catalog)
            #expect(result.rows.contains { $0.status == .added })
            #expect(result.rows.contains { $0.status == .skipped })
            render(SOPDifferenceView(difference: result), size: Sample.narrow, scheme: .light)
            render(SOPDifferenceView(difference: result), size: Sample.wide, scheme: .dark)
            #expect(try journal.read() == baseline)
            #expect(model.plans.generation == version && model.plans.items.isEmpty)
            #expect(!model.omniWrites.busy && model.taskLinks.items.isEmpty)
        }
    }

    @Test func allStatesHaveDistinctReadableMeaningWithNarrowSelectionAndLongTitles() {
        let rows = Sample.statuses.enumerated().map { index, status in
            Row(id: UUID(), position: index, line: index + SOPOutline.Policy.firstLine,
                original: status == .removed ? nil : Sample.title,
                external: status == .missing ? nil : Sample.title,
                status: status, remote: nil)
        }
        #expect(Set(Sample.statuses.map(UI.detail)).count == rows.count)
        #expect(Set(Sample.statuses.map(\.label)).count == rows.count)
        #expect(Sample.statuses.allSatisfy { !UI.marker($0).symbol.isEmpty })
        #expect(UI.detail(.sourceChanged).contains("候选"))
        #expect(UI.detail(.removed).contains("保留原任务"))
        #expect(UI.detail(.ambiguous).contains("不认领"))
        render(TableView(rows: rows, selection: rows.first?.id), size: Sample.narrow, scheme: .dark)
        render(TableView(rows: []), size: Sample.wide, scheme: .light)
    }

    @Test func selectedIdentityNeverFallsBackToLineOrTitleAfterRefresh() {
        let row = Row(id: UUID(), position: .zero, line: 1, original: Sample.title,
                      external: Sample.title, status: .completion, remote: Sample.remote)
        let other = Row(id: UUID(), position: row.position, line: row.line, original: row.original,
                        external: nil, status: .missing, remote: nil)
        #expect(UI.selected(row.id, in: [row])?.id == row.id)
        #expect(UI.selected(row.id, in: [other]) == nil)
        #expect(UI.selected(nil, in: [other]) == nil)
        #expect(UI.location(nil) == UI.noLine && UI.location(row.line) == "第 1 行")
        let source = UI.caption(UI.source, row.original, done: true)
        let task = UI.caption(UI.external, row.external, done: false)
        #expect(source.contains(UI.done) && task.contains(UI.open))
        #expect(source.contains(Sample.title) && !task.contains(Sample.remote))
        #expect(!UI.caption(UI.external, nil, done: true).contains(UI.done))
    }
}
