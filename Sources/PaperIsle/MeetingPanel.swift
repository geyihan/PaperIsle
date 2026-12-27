import SwiftUI
import IsleCore

enum MeetingUI {
    static let title = "会议纪要", button = title + "…", symbol = "calendar.badge.clock"
    static let privacy = "仅本次读取所选日历当天忙碌日程的标题、时间和地点。不会修改日历。"
    static let allow = "读取本日会议", loading = "正在核对会议…", close = "完成", empty = "当日没有忙碌日程"
    static let allDay = "全天", choose = "选择会议", retry = "重新读取"
    static let width: CGFloat = 590, height: CGFloat = 510, minimumWidth: CGFloat = 420, minimumHeight: CGFloat = 360
    static let gap: CGFloat = 12, inset: CGFloat = 18, small: CGFloat = 6
    static func time(_ row: Meeting) -> String {
        let style = Date.FormatStyle(date: .abbreviated, time: row.allDay ? .omitted : .shortened)
        let end = row.allDay ? row.end.addingTimeInterval(-1) : row.end
        return (row.allDay ? allDay + " · " : "") + row.start.formatted(style) + " – " + end.formatted(style)
    }
}

struct MeetingWindow: Identifiable, Equatable {
    let id = UUID()
    let date: Date
    let minute: Int?

    func choices(_ rows: [Meeting], calendar: Calendar = PlanPolicy.calendar) -> [Meeting] {
        guard let minute else { return rows }
        let start = calendar.startOfDay(for: date)
        return rows.filter { row in
            guard !row.allDay else { return false }
            let clock = calendar.dateComponents([.hour, .minute], from: max(start, row.start))
            return (clock.hour ?? .zero) * PlanClock.minutesPerHour + (clock.minute ?? .zero) == minute
        }
    }
}

struct MeetingPanel: View {
    typealias UI = MeetingUI
    @ObservedObject var model: Workspace
    let window: MeetingWindow
    @Environment(\.dismiss) private var dismiss
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var ticket: MeetingRequest.Ticket?
    @UIState private var request: MeetingRequest?
    @UIState private var rows = [Meeting]()
    @UIState private var selected: String?
    @UIState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            Label(UI.title, systemImage: UI.symbol).font(.title2.bold())
            Text(window.date, style: .date).foregroundStyle(.secondary)
            if !includeCalendar || !CalendarBusyFeed.enabled {
                Text(MeetingPolicy.unavailable.message).foregroundStyle(.secondary)
            } else if let request, (try? request.check()) != nil {
                if rows.isEmpty { Text(UI.empty) }
                else {
                    Picker(UI.choose, selection: $selected) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            Text(verbatim: "\(index + 1) · " + UI.time(row) + " · " + row.title).tag(Optional(row.id))
                        }
                    }.frame(maxWidth: .infinity)
                    if let row = rows.first(where: { $0.id == selected }) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: UI.small) {
                                Text(verbatim: row.title).font(.headline)
                                Text(verbatim: UI.time(row))
                                if !row.location.isEmpty { Text(verbatim: row.location).foregroundStyle(.secondary) }
                                if model.companionEnabled {
                                    CustomerBriefingButton(model: model, meeting: row, request: request)
                                }
                                MeetingNotePane(model: model, row: row, request: request)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.id(row.id)
                    }
                }
                Spacer(minLength: .zero)
                Button(UI.retry) { clear(); ticket = MeetingRequest.Ticket() }
            } else if ticket != nil {
                ProgressView(UI.loading)
            } else {
                Text(UI.privacy).fixedSize(horizontal: false, vertical: true)
                Button(UI.allow) { ticket = MeetingRequest.Ticket() }.keyboardShortcut(.defaultAction)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.red) }
            Spacer(minLength: .zero)
            HStack {
                Spacer()
                Button(UI.close) { clear(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(UI.inset)
        .frame(minWidth: UI.minimumWidth, idealWidth: UI.width, minHeight: UI.minimumHeight, idealHeight: UI.height)
        .task(id: ticket) { [ticket] in if let ticket { await load(ticket) } }
        .onReceive(CalendarBusyFeed.changes) { _ in clear() }
        .onDisappear { clear() }
    }

    private func clear() {
        ticket = nil
        request = nil
        rows = []
        selected = nil
        issue = nil
    }

    private func load(_ id: MeetingRequest.Ticket) async {
        guard ticket == id, !Task.isCancelled else { return }
        do {
            issue = nil
            let input = try MeetingRequest(on: window.date, revision: id.revision)
            let worker = Task.detached(priority: .userInitiated) { try input.read() }
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            try input.check()
            guard ticket == id else { return }
            rows = window.choices(result)
            selected = rows.first?.id
            request = input
            ticket = nil
        } catch {
            guard ticket == id, !Task.isCancelled else { return }
            clear()
            issue = (error as? Problem)?.message ?? MeetingPolicy.unavailable.message
        }
    }
}
