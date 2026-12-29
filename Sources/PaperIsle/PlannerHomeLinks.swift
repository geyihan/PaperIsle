import SwiftUI

enum PlannerHomeLink: String, CaseIterable, Identifiable, Sendable {
    case calendar, taskBoard, quadrants

    static let storageKey = "PaperIsle.planner.homeLinks"
    static let settingsTitle = "主页侧栏"
    static let settingsHint = "勾选要固定的入口，点击后在主窗口打开。"
    static let defaultLinks: [PlannerHomeLink] = [.calendar]
    static let separator: Character = ","
    static let maxEncodedLength = allCases.map(\.rawValue).joined(separator: String(separator)).utf8.count

    var id: Self { self }

    var icon: SidebarIcon {
        switch self {
        case .calendar: .plans
        case .taskBoard: .taskBoard
        case .quadrants: .quadrants
        }
    }

    var section: PlanCenter.Section {
        switch self {
        case .calendar: .calendar
        case .taskBoard: .taskBoard
        case .quadrants: .quadrants
        }
    }

    var title: String { icon.item.title }
    var symbol: String { icon.item.symbol }

    var help: String {
        switch self {
        case .calendar: PlanPolicy.help
        case .taskBoard, .quadrants: title
        }
    }
}

struct PlannerHomePins: Equatable, Sendable {
    static let `default` = PlannerHomePins(PlannerHomeLink.defaultLinks)

    let items: [PlannerHomeLink]

    init(_ links: some Sequence<PlannerHomeLink>) {
        let selected = Set(links)
        items = PlannerHomeLink.allCases.filter(selected.contains)
    }

    init(encoded: String) {
        guard encoded.utf8.count <= PlannerHomeLink.maxEncodedLength else {
            self = .default
            return
        }
        if encoded.isEmpty {
            items = []
            return
        }
        var selected = Set<PlannerHomeLink>()
        for token in encoded.split(separator: PlannerHomeLink.separator, omittingEmptySubsequences: false) {
            guard let link = PlannerHomeLink(rawValue: String(token)),
                  selected.insert(link).inserted else {
                self = .default
                return
            }
        }
        items = PlannerHomeLink.allCases.filter(selected.contains)
    }

    var encoded: String {
        items.map(\.rawValue).joined(separator: String(PlannerHomeLink.separator))
    }

    var unpinned: [PlannerHomeLink] {
        PlannerHomeLink.allCases.filter { !items.contains($0) }
    }

    func contains(_ link: PlannerHomeLink) -> Bool {
        items.contains(link)
    }

    func setting(_ link: PlannerHomeLink, pinned: Bool) -> PlannerHomePins {
        var next = Set(items)
        if pinned {
            next.insert(link)
        } else {
            next.remove(link)
        }
        return PlannerHomePins(next)
    }
}

struct PlannerHomeOptions: View {
    @AppStorage(PlannerHomeLink.storageKey) private var rawPins = PlannerHomePins.default.encoded

    var body: some View {
        ForEach(PlannerHomeLink.allCases) { link in
            Toggle(link.title, isOn: binding(for: link))
        }
    }

    private func binding(for link: PlannerHomeLink) -> Binding<Bool> {
        Binding(
            get: { PlannerHomePins(encoded: rawPins).contains(link) },
            set: { pinned in
                rawPins = PlannerHomePins(encoded: rawPins)
                    .setting(link, pinned: pinned)
                    .encoded
            }
        )
    }
}
