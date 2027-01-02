import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("全局捕获的本机草稿和任务")
struct QuickCaptureStoreTests {
    private typealias Capture = QuickCaptureStore
    private enum Sample {
        static let body = "  整理手记\r\n\tCafe\u{301} 的补充记录\n"
        static let thought = "另一条随想"
        static let task = "明天下午三点整理项目资料 30分钟"
        static let cleanTask = "整理项目资料"
        static let clock = PlanClock(hour: 15, minute: .zero)
        static let minutes = 30
        static let reference = DateComponents(year: 2026, month: 12, day: 31)
        static let tomorrow = DateComponents(year: 2027, month: 1, day: 1)
        static let invalid = "内容\u{0}无效", empty = " \n\t"
        static let letter = "字", extra = 1
        static let unavailable = Data("模拟不可挂载的知识库".utf8)
        static let reminder = "保留原件.md"
        static let blockedFolder = "absent-folder"
    }

    @Test("未挂载任何可写库时仍能捕获，重开草稿箱保留换行、缩进和组合文字")
    func withoutLibrary() async throws {
        try await WorkspaceTestStartup.run { files in
            try LocalState(examples: false).save(to: files.settings)
            try FileManager.default.createDirectory(at: files.myLibrary, withIntermediateDirectories: false)
            let reminder = files.myLibrary.appending(path: Sample.reminder)
            try Sample.unavailable.write(to: reminder, options: .withoutOverwriting)
            return reminder
        } operation: { model, reminder in
            try #require(model.writable.isEmpty)
            let note = try await Capture.save(Sample.body, as: .note, in: model)
            let thought = try await Capture.save(Sample.thought, as: .thought, in: model)
            let records = try DraftStore.load(home: model.files.home).items
            #expect(records.map(\.id) == [thought, note])
            #expect(records.allSatisfy(Capture.isDetached))
            let original = try #require(records.first { $0.id == note })
            #expect(original.body.utf8.elementsEqual(Sample.body.utf8))
            #expect(try original.preparingCopy(from: nil).body.utf8.elementsEqual(Sample.body.utf8))
            #expect(try Data(contentsOf: reminder) == Sample.unavailable)
            #expect(model.plans.items.isEmpty)
        }
    }

    @Test("草稿不会直接进入已挂载库，另存后保留原始捕获和独立的新文档")
    func saveCopy() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let book = try #require(model.writable.first?.library)
            let id = try await Capture.save(Sample.body, as: .note, in: model)
            let record = try #require(try DraftStore.load(home: model.files.home).items.first)
            #expect(record.id == id && !record.matches(book))
            #expect(try LibraryStore.load(at: book.root).revision == book.revision)
            #expect(model.activeEditor == nil)
            model.panel = .drafts(nil)
            try await model.continueDraft(record, asCopyIn: book.id)
            let editor = try #require(model.activeEditor)
            #expect(editor.asCopy && editor.input.body.utf8.elementsEqual(Sample.body.utf8))
            try #require(await editor.finish(.save))
            let saved = try #require(try LibraryStore.load(at: book.root).documents.first)
            #expect(saved.id != record.documentID && saved.body.utf8.elementsEqual(Sample.body.utf8))
            #expect(try DraftStore.load(home: model.files.home).items == [record])
        }
    }

    @Test("解析时刻与预计用时，禁用识别时保留原文；始终写入本机未归类任务")
    func scheduledAndLiteral() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let reference = try #require(PlanPolicy.calendar.date(from: Sample.reference))
            let tomorrow = try #require(PlanPolicy.calendar.date(from: Sample.tomorrow))
            let suggestion = try #require(Capture.suggestion(Sample.task, at: reference))
            let id = try await Capture.save(Sample.task, as: .task, in: model, at: reference)
            let other = try await Capture.save(Sample.task, as: .task, in: model,
                                               applySuggestion: false, at: reference)
            let items = PlanStore(home: model.files.home).items
            #expect(items.map(\.id) == [other, id])
            #expect(items.allSatisfy {
                $0.origin == .local && $0.remoteID == nil && $0.project == nil && $0.key == nil && $0.tags.isEmpty
            })
            let task = try #require(items.first { $0.id == id })
            #expect(task.title == suggestion.cleanedTitle && task.title == Sample.cleanTask)
            #expect(task.planned == tomorrow)
            #expect(task.plannedClock == Sample.clock && task.estimatedMinutes == Sample.minutes)
            let manual = try #require(items.first { $0.id == other })
            #expect(manual.title == Sample.task && manual.planned == nil && manual.estimatedMinutes == nil)
            #expect(model.drafts?.items.isEmpty == true)
        }
    }

    @Test("短横线数字候选默认不套用，显式开启才应用；纯编号和章节保留原文")
    func hyphenDateConfirmation() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            enum HyphenSample {
                static let reference = DateComponents(year: 2026, month: 12, day: 28, hour: 9)
                static let expected = DateComponents(year: 2026, month: 6, day: 10)
                static let ambiguous = "06-10 学习"
                static let cleaned = "学习"
                static let pure = "01-05"
                static let chapter = "课程第1-5讲"
            }
            let reference = try #require(PlanPolicy.calendar.date(from: HyphenSample.reference))
            let expected = try #require(PlanPolicy.calendar.date(from: HyphenSample.expected))
            let keptID = try await Capture.save(HyphenSample.ambiguous, as: .task, in: model, at: reference)
            let appliedID = try await Capture.save(HyphenSample.ambiguous, as: .task, in: model,
                                                   applySuggestion: true, at: reference)
            let pureID = try await Capture.save(HyphenSample.pure, as: .task, in: model,
                                                applySuggestion: true, at: reference)
            let chapterID = try await Capture.save(HyphenSample.chapter, as: .task, in: model,
                                                   applySuggestion: true, at: reference)
            let items = PlanStore(home: model.files.home).items
            let kept = try #require(items.first { $0.id == keptID })
            #expect(kept.title == HyphenSample.ambiguous && kept.planned == nil && kept.plannedClock == nil)
            let applied = try #require(items.first { $0.id == appliedID })
            #expect(applied.title == HyphenSample.cleaned && applied.planned == expected)
            let pure = try #require(items.first { $0.id == pureID })
            #expect(pure.title == HyphenSample.pure && pure.planned == nil)
            let chapter = try #require(items.first { $0.id == chapterID })
            #expect(chapter.title == HyphenSample.chapter && chapter.planned == nil)
        }
    }

    @Test("外部草稿变更、计划正在编辑或工作范围失效时拒写，原数据保持不变")
    func changed() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            try await Capture.save(Sample.body, as: .note, in: model)
            let home = model.files.home
            let disk = try DraftStore.load(home: home)
            let original = try #require(disk.items.first)
            _ = try disk.removing(original.id)
            await #expect(throws: Problem.self) { try await Capture.save(Sample.thought, as: .thought, in: model) }
            #expect(try DraftStore.load(home: home).items.isEmpty)
            #expect(model.drafts?.items == [original])
            model.editingPlan = true
            await #expect(throws: Problem.self) { try await Capture.save(Sample.task, as: .task, in: model) }
            model.editingPlan = false
            var prefs = model.plans.preferences
            prefs.workScope = PlanWorkScope(includedFolders: [Sample.blockedFolder])
            try model.plans.configure(prefs)
            let version = model.plans.generation
            await #expect(throws: Problem.self) { try await Capture.save(Sample.task, as: .task, in: model) }
            #expect(model.plans.generation == version && PlanStore(home: home).items.isEmpty)
        }
    }

    @Test("空白、非法控制字符、任务换行和超限原文不写入")
    func limits() throws {
        for kind in Capture.Kind.allCases {
            #expect(throws: Problem.self) { try Capture.validate(Sample.invalid, as: kind) }
            #expect(throws: Problem.self) { try Capture.validate(Sample.empty, as: kind) }
            let size = kind == .task ? PlanPolicy.maxTitle : Policy.maxNote
            try Capture.validate(String(repeating: Sample.letter, count: size), as: kind)
            #expect(throws: Problem.self) {
                try Capture.validate(String(repeating: Sample.letter, count: size + Sample.extra), as: kind)
            }
        }
        #expect(throws: Problem.self) { try Capture.validate(Sample.body, as: .task) }
    }
}
