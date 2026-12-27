import Foundation
import Observation
import IsleCore
import OSLog
import os

enum FocusDailyRule {
    static let day = Problem("工作日报只能选择今天或之前的日期。")
    static let scope = Problem("无法确认当前任务的客户、项目、标签或来源范围。请从计划中心重新选择任务后再生成日报。")
    static let singleGroup = 1
    static let local = Problem("本机和 Markdown 任务只能追加到所选客户的「全部来源」工作日报。")
    static let manual = Problem("只能追加到可手写工作总结的内部日报。写作稿和隐藏总结的模板保持原样。")
    static let limit = Problem("追加后的工作总结超过 \(WorkDayReport.summaryLimit) 字或包含无效字符，未写入日报。")
    static let history = Problem("日报已有 \(ReportPolicy.maxHistory) 个历史版本。为保留全部旧版本，本次未追加。")
    static let expired = Problem("日期、授权、任务或预览已经变化，请重新核对工作日报。")
    static let prepared = "Prepared focus selection for an internal daily report"
    static let saved = "Committed focus selection to an internal daily report"

    /// A work-day report can express one project and one tag. Never drop a
    /// planner restriction just because the report cannot represent its union.
    static func filter(for selection: PlanFilter, item: PlanItem, preferences: PlanPreferences) throws
        -> OmniTodayIndex.Filter {
        try PlanPolicy.validateDate(selection.focus)
        var result = OmniTodayIndex.Filter(customer: selection.customer)
        guard result.sources.includes(item.origin) else { throw local }
        guard selection.source == nil || (selection.source == item.origin &&
            selection.source == result.sources.planOrigin) else { throw scope }
        if !selection.selected.isEmpty {
            let valid = try selection.validatedSelection(preferences: preferences)
            guard valid == selection.selected, valid.count == singleGroup, let id = valid.first,
                  PlanProjection.matchesGroup(item, preferences: preferences, selected: valid, tagParents: [:])
            else { throw scope }
            switch preferences.group {
            case .project:
                let project: OmniTodayIndex.Project = id == PlanProjection.unassigned ? .inbox : .project(id)
                guard result.project == .all || result.project == project else { throw scope }
                result.project = project
            case .tag:
                let tag: OmniTodayIndex.Tag = id == PlanProjection.unassigned ? .untagged : .tag(id)
                guard result.tag == .all || result.tag == tag, !preferences.collapsed.contains(id)
                else { throw scope }
                result.tag = tag
            case .library:
                throw scope
            }
        }
        try WorkWeekInput.validate(result)
        return result
    }
}

/// The same customer filter as the planner's end-of-day report. Membership
/// is independent of completion, so a jot never counts as a completed task.
private struct FocusDailySource: Sendable {
    let archive: ReportArchive
    let input: WorkDayInput
    let stamp: ReportSourceStamp
    let access: MaterialReviewStamp
    let selection: PlanFilter
    let permit: OmniAutomation.Permit
    let zone = TimeZone.current.identifier
    let checkMembership: @Sendable () throws -> Void

    @MainActor init(model: Workspace, target: FocusMaterialTarget) throws {
        guard let session = model.focusSession, session.hasFocusScope else { throw FocusDailyRule.scope }
        try target.validate(model)
        let store = model.plans
        guard model.companionEnabled, let catalog = store.catalog else { throw WorkDayInput.unavailable }
        selection = session.returnFilter
        // target.validate checked that the original grouping still applies.
        // Unassigned projects, tags and libraries share the same key.
        let filter = try FocusDailyRule.filter(for: selection, item: target.item, preferences: store.preferences)
        archive = ReportArchive(home: store.reportHome)
        input = try WorkDayInput(store: store, filter: filter, shelves: model.shelves)
        stamp = ReportSourceStamp.capture(store: store, shelves: model.shelves)
        access = MaterialReviewStamp(model, customer: selection.customer)
        permit = model.omniRefresh.permit
        checkMembership = { [items = store.items, work = store.preferences.workScope, item = target.item] in
            if let tag = filter.tagID { try catalog.checkTagSelection([tag]) }
            let index = try OmniTodayIndex(catalog: catalog, items: items, workScope: work)
            var included = false
            _ = try index.visitReportItems(filter: filter) { row in
                if row.id == item.id, row.reviewIdentity == item.reviewIdentity { included = true }
            }
            guard included else { throw FocusDailyRule.scope }
        }
    }

    func context(on date: Date) throws -> ReportContext {
        try PlanPolicy.validateDate(date)
        let start = PlanPolicy.calendar.startOfDay(for: date)
        guard start <= input.opened, start <= .now else { throw FocusDailyRule.day }
        let context = ReportContext(kind: .day, date: start, filter: input.filter, zone: zone)
        try context.validate()
        return context
    }

    // WorkDayPage resolves just the completed tasks' available links. Freeze
    // those documents only when their titles actually enter the report.
    func materials(for page: WorkDayPage, entry: ReportEntry, shelves: [Shelf]) throws -> [EntryKey: CitationDocument] {
        guard entry.source.links != nil, entry.layout?.contains(.materials) != false,
              !page.documents.isEmpty else { return [:] }
        let libraries = Set(page.documents.keys.map(\.library))
        guard libraries.isDisjoint(with: access.blocked) else { throw FocusDailyRule.expired }
        var selected = [EntryKey: CitationDocument]()
        for shelf in shelves where libraries.contains(shelf.id) {
            for doc in shelf.library.documents {
                try Task.checkCancellation()
                let key = EntryKey(library: shelf.id, document: doc.id)
                guard let reference = page.documents[key] else { continue }
                guard reference.title.utf8.elementsEqual(doc.title.utf8), selected[key] == nil
                else { throw FocusDailyRule.expired }
                selected[key] = CitationDocument(entry: Entry(library: shelf.library, mode: shelf.mode, doc: doc))
            }
        }
        guard selected.count == page.documents.count else { throw FocusDailyRule.expired }
        return selected
    }

    func verifyMaterials(_ documents: [EntryKey: CitationDocument], files: WorkspaceFiles) throws {
        guard !documents.isEmpty else { return }
        try BriefingEvidence.verifyMaterials(documents) {
            try Task.checkCancellation()
            guard permit.current else { throw FocusDailyRule.expired }
            try access.checkAccess(files)
        }
    }

    /// Only read an exact matching edition. Never import a snapshot, a
    /// generated summary or a composition as handwritten recovery text.
    func entry(_ listing: ReportArchive.Listing?, in context: ReportContext) throws -> ReportEntry {
        guard let listing else {
            return ReportEntry(context: context, source: stamp.usingLinks(false),
                               content: .daily(WorkDayDraft(date: context.date)))
        }
        guard listing.context == context else { throw FocusDailyRule.scope }
        let book = try archive.read(listing.id)
        let current = book.current
        guard book.revision == listing.revision, current.context == context else { throw ReportPolicy.stale }
        guard book.history.count < ReportPolicy.maxHistory else { throw FocusDailyRule.history }
        guard case .daily(let draft) = current.content, !draft.derivedSummary, current.composition == nil,
              current.layout?.audience != .external, current.layout?.contains(.summary) != false
        else { throw FocusDailyRule.manual }
        guard current.source == stamp.usingLinks(draft.options.includeLinks).restricted(to: current.source.scope)
        else { throw PlanReport.Format.stale }
        return current
    }
}

/// Read and render off the main actor, then consume an immutable preview once.
/// Only the confirmed report is checkpointed. The plan and timer are read-only.
@MainActor
final class FocusDailyAppend {
    struct Preview: Identifiable, Sendable {
        let id: UUID
        let original: String
        let addition: String
        let markdown: String
        var summary: String { patch.body }
        var insertion: String { patch.insertion }
        var scope: String { page.day.scope }
        var date: Date { entry.context.date }
        var usesLinks: Bool { entry.source.links != nil }
        fileprivate let patch: FocusAppendPatch
        fileprivate let jotID: UUID?
        fileprivate let page: WorkDayPage
        fileprivate let documents: [EntryKey: CitationDocument]
        fileprivate let entry: ReportEntry
        fileprivate let listing: ReportArchive.Listing?
    }

    private let target: FocusMaterialTarget
    private let source: FocusDailySource
    private var request: UUID?
    private var submitted = false

    init(model: Workspace, target: FocusMaterialTarget) throws {
        self.target = target
        source = try FocusDailySource(model: model, target: target)
        try check(model)
    }

    private func check(_ model: Workspace) throws {
        try Task.checkCancellation()
        try target.validate(model)
        guard let session = model.focusSession, session.hasFocusScope,
              session.returnFilter == source.selection else { throw FocusDailyRule.scope }
        guard session.jot?.belongs(to: session, home: model.files.home) != false,
              source.permit.current, source.permit.identity == model.omniRefresh.permit.identity,
              model.companionEnabled, !model.omniWrites.busy, !model.taskTransfer.busy,
              model.omniRefresh.reading == nil, !model.omniRefresh.requiresRefresh,
              source.zone == TimeZone.current.identifier, source.archive.home == model.plans.reportHome,
              source.access.ready, source.access == MaterialReviewStamp(model, customer: session.returnFilter.customer)
        else { throw FocusDailyRule.expired }
        try source.access.checkAccess(model.files)
    }

    private func verify(_ preview: Preview, in model: Workspace) throws {
        try check(model)
        guard case .daily(let draft) = preview.entry.content,
              preview.jotID == model.focusSession?.jot?.preview?.id,
              try source.context(on: preview.date) == preview.entry.context,
              preview.summary.utf8.elementsEqual(draft.summary.utf8) else { throw FocusDailyRule.expired }
        try FocusSendGuard.check(preview.addition, in: preview.original)
        try preview.entry.source.check(store: model.plans, shelves: model.shelves)
        try source.input.verifyOutput(store: model.plans, page: preview.page, draft: draft, current: model.shelves)
    }

    // A cancellation after atomic replacement must not be reported as a
    // failed write. The last cancellation check belongs inside the lock.
    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: operation)
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func drafts(on date: Date, in model: Workspace) async throws -> [ReportArchive.Listing] {
        try Task.checkCancellation()
        guard !submitted else { throw FocusDailyRule.expired }
        let id = UUID()
        request = id
        try check(model)
        let context = try source.context(on: date)
        let rows = try await perform { [source, checkPlan = model.plans.reviewRevisionCheck()] in
            try checkPlan()
            try source.checkMembership()
            let matches = try source.archive.list().entries.filter { row in
                try Task.checkCancellation()
                return row.context == context && (try? source.entry(row, in: context)) != nil
            }
            try checkPlan()
            return matches
        }
        try check(model)
        guard request == id else { throw FocusDailyRule.expired }
        return rows
    }

    func preview(on date: Date, draft listing: ReportArchive.Listing?, text: String,
                 in model: Workspace) async throws -> Preview {
        try Task.checkCancellation()
        guard !submitted else { throw FocusDailyRule.expired }
        let id = UUID()
        request = id
        try FocusSendGuard.validate(text)
        try check(model)
        let jotID = model.focusSession?.jot?.preview?.id
        try model.focusSession?.jot?.checkSend(text)
        let context = try source.context(on: date)
        let result = try await perform { [source, checkPlan = model.plans.reviewRevisionCheck(),
                                          checkLinks = model.taskLinks.reviewRevisionCheck(),
                                          files = model.files, shelves = model.shelves] in
            try checkPlan()
            try source.checkMembership()
            let current = try source.entry(listing, in: context)
            if current.source.links != nil { try checkLinks() }
            guard case .daily(var draft) = current.content else { throw FocusDailyRule.manual }
            let original = draft.summary
            let patch = try FocusAppendPatch(original: original, text: text)
            do { try WorkDayReport.validateSummary(patch.body) }
            catch { throw FocusDailyRule.limit }
            draft.summary = patch.body
            let page = try source.input.load(date: context.date)
            if let ids = current.source.scope, ids != page.libraries { throw PlanReport.Format.stale }
            let documents = try source.materials(for: page, entry: current, shelves: shelves)
            try source.verifyMaterials(documents, files: files)
            let report = try page.report(for: draft, layout: current.layout)
            let entry = ReportEntry(context: context, source: current.source, content: .daily(draft),
                                    snapshot: report.markdown, layout: current.layout)
            try entry.validate()
            return Preview(id: id, original: original, addition: text, markdown: report.markdown,
                           patch: patch, jotID: jotID, page: page, documents: documents, entry: entry, listing: listing)
        }
        guard request == id else { throw FocusDailyRule.expired }
        try verify(result, in: model)
        ReportPolicy.log.debug("\(FocusDailyRule.prepared, privacy: .public)")
        return result
    }

    @discardableResult
    func confirm(_ preview: Preview, in model: Workspace) async throws -> ReportJournal {
        guard !submitted, request == preview.id else { throw FocusDailyRule.expired }
        request = nil
        try verify(preview, in: model)
        guard let session = model.focusSession, !session.savingDaily else { throw FocusDailyRule.expired }
        session.savingDaily = true
        defer {
            session.savingDaily = false
            if session.message == FocusPolicy.dailyBlocked { session.message = nil }
        }
        let proof = try session.jot?.sendProof(preview.addition)
        let lease = try OmniWriteCheckpoint(home: model.files.home).acquire()
        defer { withExtendedLifetime(lease) {} }
        guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
        let checkPlan = model.plans.reviewRevisionCheck()
        let checkLinks = preview.usesLinks ? model.taskLinks.reviewRevisionCheck() : nil
        let active = OSAllocatedUnfairLock(initialState: true)
        withObservationTracking {
            _ = model.focusSession?.id
        } onChange: {
            active.withLock { $0 = false }
        }
        // Check the read-only sources again under the shared directory lock.
        // ReportArchive compares the selected report's exact bytes separately.
        submitted = true
        let saved = try await perform { [source, files = model.files] in
            var entry = preview.entry
            entry.saved = .now
            let selected = preview.listing
            return try source.archive.save(entry, id: selected?.id ?? UUID(), expected: selected?.revision,
                                           checkpoint: selected != nil) {
                try checkPlan()
                try checkLinks?()
                try source.access.checkAccess(files)
                try source.verifyMaterials(preview.documents, files: files)
                try proof?.checkDisk()
                try Task.checkCancellation()
                guard active.withLock({ $0 }), source.permit.current, source.zone == TimeZone.current.identifier
                else { throw FocusDailyRule.expired }
            }
        }
        ReportPolicy.log.info("\(FocusDailyRule.saved, privacy: .public)")
        return saved
    }
}
