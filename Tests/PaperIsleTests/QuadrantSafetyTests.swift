import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("四象限归档与写入边界")
struct QuadrantSafetyTests {
    private func isolated(_ work: (PlanStore, URL) async throws -> Void) async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try await work(PlanStore(home: home), home)
    }

    private func directory(_ store: PlanStore) throws -> PlanQuadrantDirectory {
        try .init(items: store.items, preferences: store.preferences, catalog: store.catalog, filter: .init())
    }

    @Test func inheritedGradeIsReadOnlyAndUndoAffectsOnlyTheChild() async throws {
        try await isolated { store, home in
            let labels = try directory(store)
            let config = labels.defaults
            try store.updateQuadrantConfig(config, directory: labels, version: store.generation)
            let label = try labels.checked(try #require(config.tagIDs[.q1]))
            let root = PlanItem(title: "上级", tags: [label])
            let child = PlanItem(title: "子项", note: "保留", localParentID: root.id)
            try store.save(root, replacing: nil)
            try store.save(child, replacing: nil)
            let version = store.generation
            let request = PlanRequest(version: version, restricted: false, filter: PlanFilter(), omniEnabled: false,
                projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(), zone: .current,
                today: PlanPolicy.calendar.startOfDay(for: .now), timeline: false, backlog: .unscheduled)
            let page = try PlanQuadrantPage(input: .init(request: request, config: config, query: "", railQuery: ""),
                items: store.items, preferences: store.preferences, catalog: nil, dependencies: [], pending: false)
            #expect(page.grades[child.id] == .q1 && page.fallbacks[child.id] == .q1)
            let card = try #require(page.cards[.q1])
            var position = PlanQuadrantCard.Position(folded: [root.id])
            position.reveal(child.id, in: card)
            #expect(position.top == child.id && position.folded.isEmpty)
            let saved = PlanStore(home: home)
            #expect(saved.items.contains(child) && saved.items.contains(root) && version == store.generation)
            #expect(throws: (any Error).self) {
                try PlanQuadrantMove(item: child, version: version, config: config,
                                     directory: page.directory, target: nil, milestone: nil)
            }
            let change = try PlanQuadrantMove(item: child, version: version, config: config,
                                              directory: page.directory, target: .q2, milestone: nil)
            let undo = try change.applyLocal(in: store, enabled: false)
            #expect(store.items.contains(root) && undo.after.localParentID == root.id && undo.after.note == child.note)
            #expect(config.classify(undo.after.tags).quadrant == .q2)
            try undo.restore(in: store)
            #expect(store.items.contains(root) && store.items.contains(child))
        }
    }

    @Test func localAndMarkdownRoundTripWithoutTouchingSource() async throws {
        try await isolated { store, home in
            let index = try directory(store)
            let config = index.defaults
            try store.updateQuadrantConfig(config, directory: index, version: store.generation)
            let reopened = PlanStore(home: home)
            #expect(reopened.preferences.quadrantConfig == config)
            let labels = try directory(reopened)
            #expect(labels.choices.count == PlanQuadrant.allCases.count)
            let request = PlanCreationRequest(version: reopened.generation, day: nil, quadrant: .q2)
            let draft = try InlineTaskDraft.prepare(request, items: [], preferences: reopened.preferences,
                                                     catalog: nil, enabled: false, pending: false)
            #expect(!draft.useOmni && draft.planned == nil)
            #expect(draft.tagIDs.first == config.tagIDs[.q2])
            let normal = try PlanFacet.local("资料核对")
            let date = PlanPolicy.calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
            for origin in [PlanOrigin.local, .markdown] {
                var item = PlanItem(title: "保留其他信息", origin: origin, due: date, tags: [normal], note: "只读原文")
                if origin == .markdown {
                    item.key = EntryKey(library: UUID(), document: UUID())
                    item.markdown = .init(line: 1, text: "- [ ] 保留其他信息", heading: nil)
                }
                try store.save(item, replacing: nil)
                let move = try PlanQuadrantMove(item: item, version: store.generation, config: config,
                    directory: labels, target: .q3, milestone: nil)
                let undo = try move.applyLocal(in: store, enabled: false)
                let saved = try #require(store.items.first { $0.id == item.id })
                var expected = item
                expected.tags = [normal, try labels.checked(#require(config.tagIDs[.q3]))]
                #expect(saved == expected)
                #expect(throws: (any Error).self) { try move.applyLocal(in: store, enabled: false) }
                try undo.restore(in: store)
                #expect(store.items.contains(item))
                #expect(throws: (any Error).self) { try undo.restore(in: store) }
            }
        }
    }

    @Test func lastCustomLocalTagSurvivesClearingAndReopening() async throws {
        try await isolated { store, home in
            let tag = try PlanFacet.local("自定义优先级")
            let item = PlanItem(title: "分拣", tags: [tag])
            try store.save(item, replacing: nil)
            let index = try directory(store)
            let config = PlanQuadrantConfig(tagIDs: [.q1: tag.id])
            try store.updateQuadrantConfig(config, directory: index, version: store.generation)
            let move = try PlanQuadrantMove(item: item, version: store.generation, config: config,
                                             directory: index, target: nil, milestone: nil)
            let token = try move.applyLocal(in: store, enabled: false)
            let reopened = PlanStore(home: home)
            let choices = try directory(reopened)
            #expect(try choices.checked(tag.id) == tag)
            try reopened.save(PlanItem(title: "其他修改"), replacing: nil)
            #expect(throws: (any Error).self) { try token.restore(in: store) }
            #expect(throws: (any Error).self) {
                try PlanQuadrantMove(item: item, version: store.generation, config: config,
                    directory: index, target: nil, milestone: tag.id)
            }
        }
    }

    private func wire(metadata: String = "", tasks: Bool = false) -> Data {
        let task = tasks ? #"""
        {"id":"task01","title":"核对","status":"open","project":null,"parentID":null,"displayOnly":false,
         "tags":[{"id":"context","path":["其他"]},{"id":"t2","path":["组","B"]}],
         "planned":1800000000000,"due":1800086400000,"completed":null}
        """# : ""
        return Data(#"""
        {"folders":[],"folderCount":0,"projects":[],"projectCount":0,"tagCount":6,
         "tags":[{"id":"root","path":["组"]},{"id":"t1","path":["组","A"]},
         {"id":"t2","path":["组","B"]},{"id":"t3","path":["组","C"]},{"id":"t4","path":["组","D"]},
         {"id":"context","path":["其他"]}],"items":[\#(task)],"count":\#(tasks ? 1 : 0)\#(metadata)}
        """#.utf8)
    }

    private var metadata: String { #","mutuallyExclusiveTagIDs":["root"],"droppedTagIDs":[]"# }

    @Test func boundedMetadataAndLegacyDirectory() async throws {
        let legacy = wire()
        let old = try await OmniPlanReader { legacy }.readSnapshot()
        #expect(old.catalog.mutuallyExclusiveTagIDs == nil)
        for value in ["null", #"["unknown"]"#, #"["root","root"]"#, "[false]"] {
            let invalid = wire(metadata: #","mutuallyExclusiveTagIDs":"# + value)
            await #expect(throws: (any Error).self) { try await OmniPlanReader { invalid }.readSnapshot() }
        }
        let valid = wire(metadata: metadata)
        let snap = try await OmniPlanReader { valid }.readSnapshot()
        #expect(snap.catalog.mutuallyExclusiveTagIDs == ["root"])
        var dropped = snap.catalog
        dropped.droppedTagIDs = ["root"]
        let index = try PlanQuadrantDirectory(items: [], preferences: .init(), catalog: dropped, filter: .init())
        #expect(index.issue("t1") != nil)
        #expect(index.suggestions.isEmpty)
    }

    @Test("从完整快照绑定未使用标签，重启后只保留可见任务，不改外部任务与范围")
    func unusedTagsRoundTrip() async throws {
        try await isolated { store, home in
            let data = wire(metadata: metadata, tasks: true)
            let snap = try await OmniPlanReader { data }.readSnapshot()
            try store.mergeSnapshot(snap, links: [])
            let excluded = try PlanFacet.local("范围外的项目")
            let hidden = try PlanFacet.local("范围外的本机标签")
            try store.save(PlanItem(title: hidden.name, project: excluded, tags: [hidden]), replacing: nil)
            let original = store.items
            var preferences = store.preferences
            preferences.workScope = .init(excludedProjects: [excluded.id])
            try store.configure(preferences)
            let index = try directory(store)
            let candidate = try #require(index.suggestions.first)
            #expect(!index.choices.contains(hidden))
            #expect(candidate.tagIDs.count == PlanQuadrant.allCases.count)
            try store.updateQuadrantConfig(candidate, directory: index, version: store.generation)

            let reopened = PlanStore(home: home)
            #expect(reopened.preferences.quadrantConfig == candidate)
            #expect(reopened.preferences.workScope == preferences.workScope)
            #expect(reopened.items == original)
            let page = try PlanQuadrantProjection.build(items: reopened.items, preferences: reopened.preferences,
                filter: .init(), catalog: reopened.catalog, config: candidate)
            let visible = page.buckets.values.flatMap { $0 } + page.unassigned
            #expect(visible.map(\.item) == original.filter { $0.origin == .omniFocus })
        }
    }

    @Test func remoteProposalChangesTagsOnly() async throws {
        try await isolated { store, _ in
            let data = wire(metadata: metadata, tasks: true)
            let snap = try await OmniPlanReader { data }.readSnapshot()
            try store.mergeSnapshot(snap, links: [])
            let index = try directory(store)
            let config = try #require(index.suggestions.first)
            try store.updateQuadrantConfig(config, directory: index, version: store.generation)
            let original = try #require(store.items.first)
            var item = original
            item.planned = nil
            item.note = "仅本机备注"
            try store.save(item, replacing: original, reason: "本机覆盖")
            let edited = try #require(store.items.first)
            let move = try PlanQuadrantMove(item: edited, version: store.generation, config: config,
                                             directory: index, target: .q1, milestone: nil)
            #expect(throws: (any Error).self) { try move.applyLocal(in: store, enabled: true) }
            #expect(throws: (any Error).self) { try move.remoteDraft(in: store, enabled: false) }
            let change = try move.remoteDraft(in: store, enabled: true).change()
            var expected = try #require(change.before)
            #expect(expected.planned != nil)
            expected.tagIDs = ["context", "t1"]
            #expect(change.after == expected)
            #expect(change.note == nil)
        }
    }
}
