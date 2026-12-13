import Foundation
import Testing
@testable import PaperIsle

struct BoardDropTests {
    private let size = CGSize(width: 600, height: 300)
    private let status = BoardStatus(value: "待复核")

    @Test func visibleLanesAcceptDropsAtScrolledCoordinates() {
        let area = BoardDropArea(viewport: size, frames: [
            .unassigned: CGRect(x: -30, y: 0, width: 200, height: size.height),
            status: CGRect(x: 180, y: 0, width: 200, height: size.height)
        ])
        #expect(area.destination(at: CGPoint(x: 0, y: 50)) == .unassigned)
        #expect(area.destination(at: CGPoint(x: 260, y: 110)) == status)
        for point in [CGPoint(x: -5, y: 80), CGPoint(x: 175, y: 40), CGPoint(x: 645, y: 30),
                      CGPoint(x: 280, y: 305), CGPoint(x: 180, y: CGFloat.nan), CGPoint(x: CGFloat.infinity, y: 0)] {
            #expect(area.destination(at: point) == nil)
        }
    }

    @Test func overlappingLayoutsRejectAmbiguousCoordinates() {
        let frame = CGRect(origin: .zero, size: size)
        let area = BoardDropArea(viewport: size, frames: [.unassigned: frame, status: frame])
        #expect(area.destination(at: CGPoint(x: 25, y: 90)) == nil)
        #expect(BoardDropArea(viewport: size, frames: [:]).destination(at: .zero) == nil)
    }
}
