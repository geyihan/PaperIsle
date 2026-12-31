import Foundation
import Testing
@testable import PaperIsle

@Suite("看板拖拽边缘滚动")
struct TaskBoardDropTests {
    private let extent = CGSize(width: 600, height: 320)

    @Test("四个边缘返回对应方向")
    func returnsEdgeDirections() {
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 10, y: 160), extent: extent) == [.previousColumn])
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 590, y: 160), extent: extent) == [.nextColumn])
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 300, y: 10), extent: extent) == [.up])
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 300, y: 310), extent: extent) == [.down])
    }

    @Test("角落同时返回两个方向")
    func returnsCornerDirections() {
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 10, y: 10), extent: extent) == [.previousColumn, .up])
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 590, y: 310), extent: extent) == [.nextColumn, .down])
    }

    @Test("无效坐标和零边距不触发滚动")
    func rejectsInvalidCoordinates() {
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: CGFloat.nan, y: 10), extent: extent).isEmpty)
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: CGFloat.infinity, y: 10), extent: extent).isEmpty)
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 10, y: 10), extent: extent, edge: .zero).isEmpty)
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 10, y: 10), extent: .zero).isEmpty)
        #expect(TaskBoardDropEdge.directions(location: CGPoint(x: 10, y: 10),
                                              extent: CGSize(width: 40, height: 320)) == [.up])
    }
}
