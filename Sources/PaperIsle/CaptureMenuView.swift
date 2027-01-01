import SwiftUI
import IsleCore

enum CaptureMenuLayout {
    static let size = CGSize(width: 334, height: 322)
    static let summaryHeight: CGFloat = 112
    static let borderWidth = MistLayout.separator
    static let singleLine = 1
    static let issueLineLimit = 2
    static let captureTitle = "快速捕获"
    static let openMainHelp = "打开主窗口"
    static let quitHelp = "退出"
    static let shortcutTitle = "全局快捷键"
    static let summaryTitle = "今日摘要"
    static let summaryPlaceholder = "开启后显示今日容量、下一项计划与专注计时"
    static let openMainIcon = "macwindow"
    static let quitIcon = "power"
    static let captureIcon = "square.and.pencil"
}

@MainActor
struct CaptureMenuChrome<Summary: View>: View {
    let title: String
    let shortcut: String
    let issue: String?
    @Binding var shortcutEnabled: Bool
    @Binding var showSummary: Bool
    let capture: () -> Void
    let openMain: () -> Void
    let quit: () -> Void
    @ViewBuilder let summary: () -> Summary

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.gap) {
                Text(verbatim: title)
                    .font(.headline)
                    .foregroundStyle(Ink.primary)
                    .lineLimit(CaptureMenuLayout.singleLine)
                Spacer(minLength: MistLayout.gap)
                iconButton(CaptureMenuLayout.openMainIcon, help: CaptureMenuLayout.openMainHelp, action: openMain)
                iconButton(CaptureMenuLayout.quitIcon, help: CaptureMenuLayout.quitHelp, action: quit)
            }
            Button(action: capture) {
                Label(CaptureMenuLayout.captureTitle, systemImage: CaptureMenuLayout.captureIcon)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .mistPrimaryAction()
            Ink.edge.frame(height: CaptureMenuLayout.borderWidth)
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Toggle(isOn: $shortcutEnabled) {
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        Text(verbatim: CaptureMenuLayout.shortcutTitle)
                            .foregroundStyle(Ink.primary)
                        if let shortcutText = trimmed(shortcut) {
                            Text(verbatim: shortcutText)
                                .font(.caption.monospaced())
                                .foregroundStyle(Ink.secondary)
                                .lineLimit(CaptureMenuLayout.singleLine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                if let issueText = trimmed(issue) {
                    Text(verbatim: issueText)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(CaptureMenuLayout.issueLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Ink.edge.frame(height: CaptureMenuLayout.borderWidth)
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Toggle(isOn: $showSummary) {
                    Text(verbatim: CaptureMenuLayout.summaryTitle)
                        .foregroundStyle(Ink.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                Group {
                    if showSummary {
                        summary()
                    } else {
                        Text(verbatim: CaptureMenuLayout.summaryPlaceholder)
                            .font(.caption)
                            .foregroundStyle(Ink.secondary)
                    }
                }
                .padding(MistLayout.interval)
                .frame(maxWidth: .infinity, minHeight: CaptureMenuLayout.summaryHeight,
                       maxHeight: CaptureMenuLayout.summaryHeight, alignment: .leading)
                .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .clipShape(RoundedRectangle(cornerRadius: ControlLayout.radius))
                .overlay(RoundedRectangle(cornerRadius: ControlLayout.radius).stroke(Ink.edge, lineWidth: CaptureMenuLayout.borderWidth))
            }
        }
        .padding(MistLayout.toolbarInset)
        .frame(width: CaptureMenuLayout.size.width, height: CaptureMenuLayout.size.height)
        .background(Ink.sheet)
    }

    private func trimmed(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .foregroundStyle(Ink.secondary)
        }
        .buttonStyle(.borderless)
        .help(Text(verbatim: help))
        .accessibilityLabel(Text(verbatim: help))
    }
}

/// Only an open popover can mount this subtree. In particular, constructing the
/// menu must not instantiate the lazy plan store before explicit opt-in.
@MainActor
struct CaptureMenuView: View {
    @ObservedObject var model: Workspace
    @ObservedObject var controller: CaptureController
    static let panelSize = CaptureMenuLayout.size

    var body: some View {
        CaptureMenuChrome(title: Policy.displayName, shortcut: GlobalCaptureShortcut.label,
                          issue: controller.shortcutIssue,
                          shortcutEnabled: $controller.shortcutEnabled, showSummary: $controller.showSummary,
                          capture: controller.showCapture, openMain: controller.showMain, quit: controller.quit) {
            if controller.showSummary && model.calendarWorkspaceReady && !model.inProgress {
                CaptureMenuSummary(model: model, store: model.plans, refresh: model.omniRefresh)
            } else {
                Text(MenuSummaryLabel.unavailable).foregroundStyle(Ink.secondary)
            }
        }
        .paperTint()
        .environment(\.paperStyle, model.appearance.style)
        .preferredColorScheme(model.appearance.tone.scheme)
    }
}

private enum MenuSummaryLabel {
    static let unavailable = "摘要暂不可用，请在计划中心核对。"
    static let loading = "正在读取今日安排…"
    static let capacity = "容量", next = "下一项", focus = "专注"
    static let labelWidth: CGFloat = 44
    static let lines = 2
}

/// Replacing the view's identity removes the old title immediately, even if
/// cancellation of the preceding calendar read is still in progress.
private struct MenuSummaryRequest: Hashable {
    let generation: UUID
    let omniEnabled: Bool
    let calendarRevision: UUID
    let zone: TimeZone
    let minute: Date
}

@MainActor
private struct CaptureMenuSummary: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var refresh: OmniRefreshController
    @UIState private var calendarRevision = UUID()

    var body: some View {
        if store.issue != nil || (model.omniEnabled && refresh.requiresRefresh) {
            Text(MenuSummaryLabel.unavailable).foregroundStyle(Ink.secondary)
        } else {
            TimelineView(.everyMinute) { clock in
                let key = MenuSummaryRequest(generation: store.generation, omniEnabled: model.omniEnabled,
                                             calendarRevision: calendarRevision, zone: .current,
                                             minute: clock.date)
                CaptureSummaryRows(model: model).id(key)
            }
            .onReceive(CalendarBusyFeed.changes) { _ in calendarRevision = UUID() }
        }
    }
}

@MainActor
private struct CaptureSummaryRows: View {
    private typealias Copy = MenuSummaryLabel
    let model: Workspace
    @UIState private var summary: CaptureDaySummary?
    @UIState private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            if let summary {
                row(Copy.capacity, summary.capacity)
                row(Copy.next, summary.next)
                // FocusSessionState owns its clock. Observing its label here
                // never restarts the asynchronous plan read.
                row(Copy.focus, CaptureDaySummary.focusLabel(model))
            } else if failed {
                Text(Copy.unavailable).foregroundStyle(Ink.secondary)
            } else {
                ProgressView(Copy.loading).controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            do {
                let value = try await CaptureDaySummary.load(model)
                try Task.checkCancellation()
                summary = value
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
            Text(verbatim: label).foregroundStyle(Ink.secondary)
                .frame(width: Copy.labelWidth, alignment: .leading)
            Text(verbatim: value).foregroundStyle(Ink.primary)
                .monospacedDigit().lineLimit(Copy.lines).help(value)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
