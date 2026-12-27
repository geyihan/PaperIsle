import SwiftUI
import OSLog
import IsleCore

/// Keep the store generation, local day and output approval bound to one preview.
struct DayPersonalReportPreview: View {
    struct Input: Identifiable, Sendable {
        let id = UUID()
        let zone = TimeZone.current
        let snapshot: DayRoutineModel.EveningSnapshot
        let version: UUID
        let needsCatalog: Bool
    }

    private enum Copy {
        static let close = "返回收尾", save = "另存为…", copy = "复制 Markdown"
        static let hint = "仅含任务标题、来源、状态和时间。分享前核对学习与工作内容。"
        static let approve = "已核对本机和 Markdown 任务，允许输出"
        static let copied = "已复制 Markdown。", saved = "已保存 Markdown 文件。"
        static let failed = "无法写入剪贴板。", generating = "正在生成个人日报…"
        static let invalid = "范围、计划或时区已变化，请返回收尾重新生成。"
        static let unavailable = "无法生成个人日报", icon = "exclamationmark.triangle"
    }

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var sync: OmniRefreshController
    let input: Input
    let filter: PlanFilter
    let back: () -> Void

    @UIState private var report: PlanReport?
    @UIState private var consent = CustomerReportConsent()
    @UIState private var invalidated = false
    @UIState private var saving = false
    @UIState private var issue: String?
    @UIState private var notice: String?

    private var stale: Bool {
        invalidated || store.issue != nil || store.generation != input.version ||
            input.snapshot.filter != filter || input.zone != .current ||
            (input.needsCatalog && (!model.omniEnabled || sync.requiresRefresh))
    }

    private var approved: Bool {
        consent.allows(input.snapshot.filter.customer?.sources, preview: input.id)
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack {
                Text(DayReportText.name).font(.title3.weight(.semibold))
                Spacer()
                Text(input.snapshot.day.formatted(Desktop.dateFormat)).foregroundStyle(Ink.secondary)
            }.padding(PlannerLayout.margin)
            Divider()
            Group {
                if stale {
                    BlankState(symbol: Copy.icon, title: Copy.unavailable, detail: Copy.invalid)
                } else if let report {
                    ScrollView {
                        Text(verbatim: report.markdown)
                            .font(.callout.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(PlannerLayout.margin)
                    }
                } else if let issue {
                    BlankState(symbol: Copy.icon, title: Copy.unavailable, detail: issue)
                } else {
                    ProgressView(Copy.generating)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Ink.paper)
            Divider()
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                if !stale, report != nil {
                    if input.snapshot.filter.customer?.sources == .all {
                        Toggle(Copy.approve, isOn: Binding(get: { approved }, set: {
                            consent.set($0, for: input.id)
                        })).toggleStyle(.checkbox)
                    }
                    if let issue {
                        Text(issue).foregroundStyle(.red)
                    } else {
                        Text(notice ?? Copy.hint).foregroundStyle(Ink.secondary)
                    }
                }
                HStack(spacing: PlannerLayout.gap) {
                    Button(Copy.close, action: back).keyboardShortcut(.cancelAction)
                    Spacer()
                    if saving { ProgressView().controlSize(.small) }
                    Button(Copy.copy, action: copy).disabled(!canOutput)
                    Button(Copy.save, action: save).mistPrimaryAction().disabled(!canOutput)
                }
            }.padding(PlannerLayout.margin)
        }
        .disabled(saving).interactiveDismissDisabled(saving)
        .task { await generate() }
        .task {
            guard !stale else { return }
            do { try await store.monitorRevision(input.version) }
            catch { if !Task.isCancelled { invalidate() } }
        }
        .task {
            guard !stale, input.snapshot.group == .library else { return }
            do { try await store.taskLinks.monitorRevision() }
            catch { if !Task.isCancelled { invalidate() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in invalidate() }
    }

    private var canOutput: Bool { !stale && approved && report != nil && !saving }

    private func invalidate() {
        invalidated = true
        report = nil
        consent.set(false, for: nil)
        Desktop.log.warning("Personal day report preview invalidated")
    }

    private func generate() async {
        guard !stale else { return }
        let job = Task.detached(priority: .userInitiated) { [snapshot = input.snapshot] in
            try snapshot.personalReport()
        }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await job.value },
                                                              onCancel: { job.cancel() })
            guard !Task.isCancelled, !stale else { return }
            report = value
            Desktop.log.info("Personal day report prepared from local snapshot")
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            issue = error.localizedDescription
            Desktop.log.warning("Personal day report generation failed")
        }
    }

    private func checkedReport() -> PlanReport? {
        guard canOutput else { return nil }
        do {
            try store.checkRevision(input.version)
            if input.snapshot.group == .library { try store.taskLinks.checkRevision() }
            return report
        } catch {
            invalidate()
            return nil
        }
    }

    private func copy() {
        guard let value = checkedReport() else { return }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(value.markdown, forType: .string) else {
            issue = Copy.failed
            Desktop.log.warning("Personal day report clipboard write failed")
            return
        }
        issue = nil
        notice = Copy.copied
        Desktop.log.info("Personal day report copied")
    }

    private func save() {
        guard canOutput, let report,
              let file = MarkdownExport.destination(named: MarkdownExport.filename(report.filename)),
              let value = checkedReport(), value.markdown == report.markdown else { return }
        issue = nil
        notice = nil
        saving = true
        let protected = model.shelves.map(\.library.root) + [Desktop.home]
        Task { @MainActor in
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MarkdownExport.report.write(value.markdown, to: file, excluding: protected)
                }.value
                notice = Copy.saved
                Desktop.log.info("Personal day report saved")
            } catch {
                issue = error.localizedDescription
                Desktop.log.warning("Personal day report export failed")
            }
        }
    }
}
