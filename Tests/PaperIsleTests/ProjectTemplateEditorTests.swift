import AppKit
import SwiftUI
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目模板编辑与配套资料预览", .serialized)
struct ProjectTemplateEditorTests {
    private typealias UI = ProjectTemplateEditor.UI
    private enum Sample {
        static let name = "示例客户"
        static let project = "交付准备"
        static let compact = CGSize(width: 530, height: 270)
        static let regular = CGSize(width: 760, height: 390)
    }

    private func editor(_ text: String = ProjectTemplate.example, customer: String = Sample.name,
                        start: Date = ActionFixture.now) -> ProjectTemplateEditor {
        ProjectTemplateEditor(pattern: .constant(text), customer: .constant(customer), start: .constant(start)) {
            Issue.record("显示编辑器不应触发预览")
        }
    }

    private func render(_ view: some View, size: CGSize, mode: ColorScheme) {
        _ = NSApplication.shared
        let contents = view.environment(\.colorScheme, mode).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: contents)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize == size)
    }

    @Test func validWorkingCopyAndDateAreRequiredBeforePreview() {
        #expect(editor().ready)
        for invalid in ["", "\n ", "步骤\u{0}名称", String(repeating: "a", count: Policy.maxNote + 1)] {
            #expect(!editor(invalid).ready)
        }
        for invalid in ["", "  ", "甲\n乙", String(repeating: "字", count: Policy.maxName + 1)] {
            #expect(!editor(customer: invalid).ready)
        }
        #expect(!editor(start: .distantPast).ready)
        #expect(!editor(start: Date(timeIntervalSinceReferenceDate: .nan)).ready)
    }

    @Test func pasteAndRestoreRespectExactTextAndUTF16Boundaries() {
        let text = "- 𠮷野 café"
        let name = (text as NSString).range(of: "𠮷")
        #expect(UI.allows(name, in: text, replacement: "新"))
        #expect(!UI.allows(NSRange(location: name.location, length: 1), in: text, replacement: "新"))
        #expect(!UI.allows(NSRange(location: .zero, length: .max), in: text, replacement: "新"))
        let full = NSRange(location: .zero, length: text.utf16.count)
        let limit = String(repeating: "字", count: Policy.maxNote)
        #expect(UI.allows(full, in: text, replacement: limit))
        #expect(!UI.allows(full, in: text, replacement: limit + "超"))
        #expect(!UI.allows(full, in: text, replacement: String(repeating: "a", count: TaskPaperDocument.inputLimit + 1)))
        let restore = ProjectTemplateEditor.Restore(before: text)
        #expect(restore.matches(text))
        #expect(!restore.matches(text.decomposedStringWithCanonicalMapping))
        #expect(!restore.matches(ProjectTemplate.example))
    }

    @Test func selectionFollowsExactDocumentIDsAndDoesNotFallbackAcrossInstances() throws {
        func documents() throws -> [ProjectTemplate.Output] {
            try ProjectTemplate(pattern: ProjectTemplate.example, customer: Sample.name, project: Sample.project,
                                start: ActionFixture.now, calendar: PlanPolicy.calendar).documents
        }
        let original = try documents(), replacement = try documents()
        let first = try #require(original.first)
        for output in original {
            let preview = ProjectTemplatePreview(documents: original, selected: .constant(output.id))
            #expect(preview.current?.title == output.title && preview.current?.body == output.body)
        }
        #expect(ProjectTemplatePreview(documents: original, selected: .constant(nil)).current == nil)
        for rows in [replacement, [first, first], []] {
            let stale = ProjectTemplatePreview(documents: rows, selected: .constant(first.id))
            #expect(stale.current == nil)
        }
    }

    @Test func nativeEditorsAndPreviewFitBothWindowSizesWithoutStartingActions() throws {
        let template = try ProjectTemplate(pattern: ProjectTemplate.example, customer: Sample.name,
                                           project: Sample.project, start: ActionFixture.now,
                                           calendar: PlanPolicy.calendar)
        let preview = ProjectTemplatePreview(documents: template.documents,
                                            selected: .constant(template.documents.first?.id))
        for (size, mode) in [(Sample.compact, ColorScheme.dark), (Sample.regular, ColorScheme.light)] {
            render(editor(), size: size, mode: mode)
            render(preview, size: size, mode: mode)
        }
        render(editor(start: .distantPast), size: Sample.compact, mode: .light)
    }
}
