import AppKit
import Foundation
import IsleCore
import OSLog

enum FocusPolicy: LocalArchivePolicy {
    static let file = "focus-resume.json"
    static let maxBytes = 256 * 1024
    static let version = 1
    static let unavailable = Problem("未能读写本机专注草稿，已保留原记录。请检查资料目录。")
    static let stale = Problem("本机已有待恢复的专注记录，未覆盖。")
    static let note = "专注备注"
    static let defaultRound = 25
    static let longRound = 45
    static let customRound = 5...240
    static let sound = NSSound.Name("Glass")
    static let maxSeconds = PlanCapacitySettings.actualMinutesRange.upperBound * FocusTimerMath.secondsPerMinute
    static let recoverJots = "找回专注随手记…"
    static let unverifiedScope = Problem("无法恢复原筛选范围。请保留草稿，结束本次专注后从计划中心重新选择任务。")
    static let dailyBlocked = "工作日报正在保存，请等待保存结果再结束或切换专注。"
    static let childBlocked = "请先处理尚未提交的子任务标题，再结束或切换专注。"
    static let switchTitle = "切换专注任务前，处理当前记录"
    static let keepCurrent = "留在当前任务"
    static let save = "保存并切换"
    static let discard = "放弃并切换"
    static let resumed = "已恢复上次专注，计时已暂停。"
    static let finished = "本轮专注已结束。"
    static let wake = "休眠期间已暂停。"
}

/// Preserve the branch, never its old set of descendants. A missing scope
/// denotes a legacy draft or a group filter that cannot be safely restored.
enum FocusReturnScope: Codable, Equatable {
    case unfiltered
    case source(PlanOrigin)
    case customer(OmniCustomerScope, source: PlanOrigin?)

    init?(_ filter: PlanFilter) {
        guard filter.selected.isEmpty else { return nil }
        if let customer = filter.customer { self = .customer(customer, source: filter.source) }
        else if let source = filter.source { self = .source(source) }
        else { self = .unfiltered }
    }

    var filter: PlanFilter {
        var filter = PlanFilter(scope: .day)
        switch self {
        case .unfiltered: break
        case .source(let source): filter.source = source
        case .customer(let customer, let source):
            filter.customer = customer
            filter.source = source
        }
        return filter
    }

    func validate() throws {
        if case .customer(let customer, let source) = self {
            try customer.validate()
            guard source == nil || source == customer.sources.planOrigin else { throw FocusPolicy.unavailable }
        }
    }
}

/// A paused, local-only draft, not a second source of recorded minutes.
/// Retain the original note for conflict detection, never serialize application objects or task titles.
struct FocusResume: Codable, Equatable {
    let schema: Int
    let taskID: UUID
    let identity: UUID
    let original: String
    let draft: String
    let elapsed: Int
    let banked: Int
    let countdown: Int?
    let sleep: Int
    var scope: FocusReturnScope? = nil

    func validate() throws {
        try scope?.validate()
        guard schema == FocusPolicy.version,
              (.zero...FocusPolicy.maxSeconds).contains(banked),
              (.zero...(FocusPolicy.maxSeconds - banked)).contains(elapsed),
              (.zero...FocusPolicy.maxSeconds).contains(sleep) else { throw FocusPolicy.unavailable }
        if let countdown {
            guard (1...FocusPolicy.customRound.upperBound).contains(countdown),
                  elapsed <= countdown * FocusTimerMath.secondsPerMinute else { throw FocusPolicy.unavailable }
        }
        for text in [original, draft] {
            try PlanPolicy.check(text, FocusPolicy.note, limit: PlanPolicy.maxNote, lines: true, empty: true)
        }
    }

    private typealias File = LocalArchiveFile<FocusPolicy>

    func persist(home: URL) throws {
        try validate()
        let file = try File(home: home)
        let old = try file.read()
        if let old, try JSONDecoder().decode(Self?.self, from: old) != nil { throw FocusPolicy.stale }
        try file.publish(JSONEncoder().encode(self), replacing: old)
    }

    /// Consume only a validated draft under compare-and-replace. A second launch cannot replay saved minutes.
    static func take(home: URL) throws -> Self? {
        let file = try File(home: home)
        guard let data = try file.read(), let value = try JSONDecoder().decode(Self?.self, from: data) else { return nil }
        try value.validate()
        try file.publish(JSONEncoder().encode(Self?.none), replacing: data)
        return value
    }
}

extension Workspace {
    func resumeFocusIfNeeded() {
        guard focusSession == nil, FileManager.default.fileExists(
            atPath: files.home.appending(path: FocusPolicy.file).path) else { return }
        do {
            guard let saved = try FocusResume.take(home: files.home) else { return }
            let session = FocusSessionState(resuming: saved)
            installFocus(session)
            PlanArchivePolicy.log.info("Recovered paused focus session")
        } catch {
            PlanArchivePolicy.log.error("Focus recovery unavailable, preserving existing draft")
            report(FocusPolicy.unavailable)
        }
    }

    func installFocus(_ session: FocusSessionState) {
        session.onCountdownFinished = { [weak session] in
            session?.collapsed = false
            session?.message = FocusPolicy.finished
            if NSSound(named: FocusPolicy.sound)?.play() != true { NSSound.beep() }
        }
        planner.focusSession = session
    }

    func protectFocusDrafts(_ session: FocusSessionState) -> Bool {
        guard !session.savingDaily else {
            session.collapsed = false
            session.message = FocusPolicy.dailyBlocked
            return false
        }
        guard !session.childDraft.hasPendingDraft else {
            session.collapsed = false
            session.message = FocusPolicy.childBlocked
            if case .planner = panel { panel = nil }
            return false
        }
        return protectFocusJot(session)
    }

    /// Run last, after the tab decision. A failed write cancels termination, leaving the editable session intact.
    func stageFocusExit() -> Bool {
        guard let session = focusSession else { return true }
        guard protectFocusDrafts(session) else { return false }
        session.pause()
        do {
            guard session.hasPendingDraft else { return true }
            try session.checkpoint().persist(home: files.home)
            PlanArchivePolicy.log.info("Paused focus session saved for next launch")
            return true
        } catch {
            session.collapsed = false
            session.message = error.localizedDescription
            PlanArchivePolicy.log.error("Could not checkpoint focus session, cancelling quit")
            report(error)
            return false
        }
    }

    func allowFocusSwitch(_ session: FocusSessionState) -> Bool {
        guard protectFocusDrafts(session) else { return false }
        session.pause()
        guard session.hasPendingDraft else { return true }
        if session.sleepSeconds > .zero {
            session.collapsed = false
            panel = nil
            return false
        }
        let prompt = NSAlert()
        prompt.messageText = FocusPolicy.switchTitle
        prompt.informativeText = "保存将保留本机备注并累计 \(session.pendingMinutes) 分钟。未满一分钟的余数不计入实际工时。"
        prompt.addButton(withTitle: FocusPolicy.save)
        prompt.addButton(withTitle: FocusPolicy.keepCurrent).keyEquivalent = "\u{1B}"
        prompt.addButton(withTitle: FocusPolicy.discard).hasDestructiveAction = true
        switch prompt.runModal() {
        case .alertFirstButtonReturn:
            do { try session.save(to: plans, recordTime: true); return true }
            catch {
                session.message = error.localizedDescription
                session.collapsed = false
                report(error)
                return false
            }
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }
}
