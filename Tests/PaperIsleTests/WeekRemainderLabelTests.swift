import Testing
@testable import PaperIsle

@Suite("部分已排的时长说明")
struct WeekRemainderLabelTests {
    private enum Sample {
        static let recorded = 1_801, future = 45, gap = 30, negative = -1
    }
    private typealias S = Sample
    private typealias Copy = WeekRemainderLabel.Copy

    @Test("实际投入保留秒数，未来已排和待补时长分别显示")
    func estimatedInactive() {
        let label = WeekRemainderLabel(actualSeconds: S.recorded, futureMinutes: S.future, gapMinutes: S.gap, active: false)
        #expect(label.actual == Copy.actualPrefix + PlanWorkFormat.duration(S.recorded))
        #expect(label.future == Copy.futurePrefix + PlanTimeModel.formatMinutes(S.future))
        #expect(label.gap == Copy.gapPrefix + PlanTimeModel.formatMinutes(S.gap))
        #expect(!label.isUnestimated && label.activeNotice == nil)
    }

    @Test("本段尚未结束时给出核对提示")
    func zeroGapActive() {
        let label = WeekRemainderLabel(actualSeconds: S.recorded, futureMinutes: S.future, gapMinutes: .zero, active: true)
        #expect(label.gap == Copy.gapPrefix + PlanTimeModel.formatMinutes(.zero))
        #expect(!label.isUnestimated && label.activeNotice == Copy.active)
    }

    @Test("未估时和未记录的情况不显示虚构的补排时长", arguments: [true, false])
    func unestimated(active: Bool) {
        let label = WeekRemainderLabel(actualSeconds: .zero, futureMinutes: S.future, gapMinutes: nil, active: active)
        #expect(label.actual == Copy.actualPrefix + Copy.noRecord)
        #expect(label.future == Copy.futurePrefix + PlanTimeModel.formatMinutes(S.future))
        #expect(label.gap == Copy.unestimated && label.isUnestimated)
        #expect(label.activeNotice == (active ? Copy.active : nil))
    }

    @Test("显示层不会出现负时长")
    func clampsNegativeInputs() {
        let clamped = WeekRemainderLabel(actualSeconds: S.negative, futureMinutes: S.negative, gapMinutes: S.negative, active: false)
        let zero = WeekRemainderLabel(actualSeconds: .zero, futureMinutes: .zero, gapMinutes: .zero, active: false)
        #expect(clamped == zero)
    }
}
