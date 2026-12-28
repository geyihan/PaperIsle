import SwiftUI

/// Week summary, column headers and row markers share a state palette. The
/// colors stay independent of the user's app accent, including in dark mode.
enum WeekPlanStyle {
    private static func tint(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(PaperSwatch(light, dark, plain: (light, dark)))
    }

    static let running = tint(0x2563eb, 0x79a7ff)
    static let selected = tint(0xeff6ff, 0x192f51)
    static let waiting = tint(0xadadad, 0x96989e)
    static let done = tint(0x059669, 0x48d9a2)
    static let overdue = tint(0xd97706, 0xffb453)
    struct Badge {
        let ink: Color
        let fill: Color
    }

    private static let mint = Badge(ink: tint(0x047857, 0x76e5bf), fill: tint(0xecfdf5, 0x123f35))
    private static let badges = [
        mint,
        Badge(ink: tint(0x1d4ed8, 0xa4c7ff), fill: tint(0xeff6ff, 0x192f51)),
        Badge(ink: tint(0xbe185d, 0xfcb1ce), fill: tint(0xfdf2f8, 0x48223a)),
        Badge(ink: tint(0x92400e, 0xffce90), fill: tint(0xfff7ed, 0x422f1d)),
        Badge(ink: tint(0x0e7490, 0x98e6f8), fill: tint(0xecfeff, 0x143847)),
        Badge(ink: tint(0x6d28d9, 0xd0b6ff), fill: tint(0xf5f3ff, 0x372659))
    ]
    private static let projectTint = 0.12

    static func badge(for item: PlanItem, group: PlanGroup) -> Badge {
        let key: String?
        switch group {
        case .project:
            guard let project = item.project else { return mint }
            let tone = GanttPalette.projectColor(project.id)
            return Badge(ink: tone, fill: tone.opacity(projectTint))
        case .tag: key = item.tags.first?.fullName
        case .library: key = item.libraryName
        }
        guard let key else { return mint }
        return PlanPaletteChoice.pick(key, from: badges, fallback: mint)
    }

    static func showsCapacity(_ summary: DayCapacitySummary) -> Bool {
        summary.isOverloaded || summary.mode == .count || summary.meetingMinutes > .zero || summary.scheduledMinutes > .zero
    }
    static let track = tint(0xd1fae5, 0x205546)
    static let divider = tint(0xe5e5e5, 0x48484a)
    static let secondary = tint(0x707070, 0xbdbdc4)
    static let amber = tint(0x945200, 0xf8bb52)
    static let star = tint(0xe59a00, 0xffc146)
    static let date = tint(0x999999, 0xc0c1c6)
    static let sectionGap: CGFloat = 20
    static let radius: CGFloat = 16
    static let dayInset: CGFloat = 12, narrowDayInset: CGFloat = 6
    static let taskTitleLines = 4
    static let capacityInset: CGFloat = 39
    static let rateTrack: CGFloat = 8
    static let dayTop: CGFloat = 16
    static let dayFont: CGFloat = 25
    static let dayLabel: CGFloat = 12
    static let dot: CGFloat = 6
    static let caption: CGFloat = 11.5
    static let trackHeight: CGFloat = 6
    static let hairline: CGFloat = 1
    static let dayCountSpacing: CGFloat = 8
    static let gap: CGFloat = 6
    static let rowGap: CGFloat = 23
}

struct WeekPlanTrack: View {
    let fraction: Double
    var background = WeekPlanStyle.track
    var height = WeekPlanStyle.trackHeight
    var tint = WeekPlanStyle.done

    var body: some View {
        GeometryReader { size in
            let ratio = fraction.isFinite ? min(1, max(.zero, fraction)) : .zero
            Capsule().fill(background)
                .overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: size.size.width * ratio)
                }
        }
        .frame(height: height).accessibilityHidden(true)
    }
}
