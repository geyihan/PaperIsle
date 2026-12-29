import Testing
@testable import PaperIsle

@Suite struct PlannerHomeLinksTests {
    @Test func defaultsToCalendarOnly() {
        let defaults = PlannerHomePins.default
        #expect(defaults.items == [.calendar])
        #expect(defaults.unpinned == [.taskBoard, .quadrants])
        #expect(defaults.contains(.calendar))
        #expect(!defaults.contains(.taskBoard))
        #expect(!defaults.contains(.quadrants))
        #expect(defaults.encoded == PlannerHomeLink.calendar.rawValue)
    }

    @Test func togglesPreserveCanonicalOrder() {
        var pins = PlannerHomePins.default
        pins = pins.setting(.quadrants, pinned: true)
        #expect(pins.items == [.calendar, .quadrants])
        #expect(pins.unpinned == [.taskBoard])

        pins = pins.setting(.taskBoard, pinned: true)
        #expect(pins.items == [.calendar, .taskBoard, .quadrants])
        #expect(pins.unpinned.isEmpty)

        pins = pins.setting(.taskBoard, pinned: true)
        #expect(pins.items == [.calendar, .taskBoard, .quadrants])

        pins = pins.setting(.calendar, pinned: false)
        #expect(pins.items == [.taskBoard, .quadrants])

        pins = pins.setting(.calendar, pinned: false)
        #expect(pins.items == [.taskBoard, .quadrants])

        pins = pins.setting(.taskBoard, pinned: false).setting(.quadrants, pinned: false)
        #expect(pins.items.isEmpty)
        #expect(pins.unpinned == PlannerHomeLink.allCases)
    }

    @Test func explicitEmptySelectionRoundTrips() {
        let empty = PlannerHomePins([])
        #expect(empty.encoded == "")
        #expect(PlannerHomePins(encoded: "").items.isEmpty)
        #expect(PlannerHomePins.default.setting(.calendar, pinned: false).encoded == "")
        #expect(PlannerHomePins(encoded: "").unpinned == [.calendar, .taskBoard, .quadrants])
    }

    @Test func encodesAndDecodesAllCombinationsInCanonicalOrder() {
        let cases: [[PlannerHomeLink]] = [
            [],
            [.calendar],
            [.taskBoard],
            [.quadrants],
            [.quadrants, .calendar],
            [.taskBoard, .calendar],
            [.quadrants, .taskBoard],
            [.quadrants, .taskBoard, .calendar]
        ]
        for selection in cases {
            let pins = PlannerHomePins(selection)
            let expected = PlannerHomeLink.allCases.filter(selection.contains)
            #expect(pins.items == expected)
            #expect(PlannerHomePins(encoded: pins.encoded).items == expected)
        }
        #expect(PlannerHomePins(encoded: "quadrants,calendar").encoded == "calendar,quadrants")
        #expect(PlannerHomePins(PlannerHomeLink.allCases).encoded.utf8.count == PlannerHomeLink.maxEncodedLength)
    }

    @Test(arguments: [
        "unknown",
        "calendar,unknown",
        "calendar,calendar",
        "taskBoard,taskBoard",
        "calendar,taskBoard,calendar",
        ",",
        "calendar,",
        ",calendar",
        "calendar,,taskBoard",
        " ",
        "calendar, taskBoard",
        "Calendar",
        String(repeating: "a", count: PlannerHomeLink.maxEncodedLength + 1),
        String(repeating: "calendar,", count: 20),
        String(repeating: "计", count: PlannerHomeLink.maxEncodedLength)
    ])
    func invalidValuesFallBackToCalendar(_ raw: String) {
        #expect(PlannerHomePins(encoded: raw) == .default)
    }

    @Test func entryMappingsAndOrderMatchContract() {
        #expect(PlannerHomeLink.allCases == [.calendar, .taskBoard, .quadrants])
        #expect(PlannerHomeLink.settingsTitle == "主页侧栏")
        #expect(PreferencesPage.matching("主页侧栏 任务看板") == [.planner])
        #expect(SidebarIcon.plans.rawValue == "plans")
        #expect(SidebarIcon.today.rawValue == "today")

        #expect(PlannerHomeLink.calendar.id == .calendar)
        #expect(PlannerHomeLink.calendar.icon == .plans)
        #expect(PlannerHomeLink.calendar.section == .calendar)
        #expect(PlannerHomeLink.calendar.title == SidebarIcon.plans.item.title)
        #expect(PlannerHomeLink.calendar.symbol == SidebarIcon.plans.item.symbol)
        #expect(PlannerHomeLink.calendar.help == PlanPolicy.help)

        #expect(PlannerHomeLink.taskBoard.id == .taskBoard)
        #expect(PlannerHomeLink.taskBoard.icon == .taskBoard)
        #expect(PlannerHomeLink.taskBoard.section == .taskBoard)
        #expect(PlannerHomeLink.taskBoard.title == TaskBoardUI.title)
        #expect(PlannerHomeLink.taskBoard.symbol == TaskBoardUI.icon)

        #expect(PlannerHomeLink.quadrants.id == .quadrants)
        #expect(PlannerHomeLink.quadrants.icon == .quadrants)
        #expect(PlannerHomeLink.quadrants.section == .quadrants)
        #expect(PlannerHomeLink.quadrants.title == PlanQuadrantUI.title)
        #expect(PlannerHomeLink.quadrants.symbol == PlanQuadrantUI.icon)
    }
}
