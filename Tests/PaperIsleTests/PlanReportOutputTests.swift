import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct PlanReportOutputTests {
    private enum Sample {
        static let title = "核对交接清单"
        static let privateNote = "内部讨论记录"
        static let protected = "纸屿资料"
        static let alias = "资料快捷方式"
        static let occupied = "已有文件"
        static let blank = "  \n"
    }

    private func sample() throws -> PlanReport {
        let filter = PlanFilter()
        let item = PlanItem(title: Sample.title, planned: filter.focus, note: Sample.privateNote)
        let page = try PlanProjection.make(items: [item], preferences: PlanPreferences(), filter: filter)
        return try PlanReport.make(page: page, filter: filter, group: .tag)
    }

    private func inFolder(_ work: (URL, URL, URL) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let folder = root.appending(path: Sample.protected, directoryHint: .isDirectory)
        let alias = root.appending(path: Sample.alias, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createSymbolicLink(at: alias, withDestinationURL: folder)
        try work(root, folder, alias)
    }

    @Test func draftAndStandaloneFileUseTheSameSnapshot() throws {
        let report = try sample()
        let draft = try report.draft()
        #expect(draft.title == report.title && draft.body == report.body)
        #expect(!draft.body.contains(Sample.privateNote) && !draft.body.contains(report.title))
        #expect(draft.body.contains(Sample.title) && draft.sources.isEmpty)
        try inFolder { root, folder, _ in
            let destination = root.appending(path: MarkdownExport.filename(report.filename))
            try MarkdownExport.report.write(report.markdown, to: destination, excluding: [folder])
            #expect(try Data(contentsOf: destination) == Data(report.markdown.utf8))
            #expect(throws: Problem.self) {
                try MarkdownExport.report.write(Sample.occupied, to: destination, excluding: [folder])
            }
            #expect(try Data(contentsOf: destination) == Data(report.markdown.utf8))
        }
    }

    @Test func invalidOrProtectedTargetsLeaveNoPartialFiles() throws {
        let report = try sample()
        try inFolder { root, folder, alias in
            let name = MarkdownExport.filename(report.filename)
            let target = root.appending(path: name)
            let link = root.appending(path: MarkdownExport.filename(Sample.alias))
            let manager = FileManager.default
            try manager.createSymbolicLink(at: link, withDestinationURL: folder.appending(path: name))
            let before = try manager.contentsOfDirectory(atPath: root.path).sorted()
            for invalid in [folder.appending(path: name), alias.appending(path: name), link,
                            root.appending(path: "." + name), root.appending(path: name + ".txt")] {
                #expect(throws: Problem.self) {
                    try MarkdownExport.report.write(report.markdown, to: invalid, excluding: [folder])
                }
            }
            for text in [Sample.blank, String(repeating: "x", count: Policy.maxRecord + 1)] {
                #expect(throws: Problem.self) { try MarkdownExport.report.write(text, to: target, excluding: [folder]) }
            }
            #expect(try manager.contentsOfDirectory(atPath: folder.path).isEmpty)
            #expect(try manager.contentsOfDirectory(atPath: root.path).sorted() == before)
        }
    }
}
