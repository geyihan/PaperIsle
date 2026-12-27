import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("TaskPaper 行属性")
struct TaskPaperFieldsTests {
    private enum Sample {
        static let line = 17
        static let prefix = "示例任务 "
        static let address = "寄给 tester@example.invalid"
        static let repeats = "@repeat(FREQ=WEEKLY;BYDAY=MO,TH)"
    }

    private func reject(_ value: String, line: Int = Sample.line) {
        do {
            _ = try TaskPaperFields(value, line: line)
            Issue.record("无效行不能产生部分解析结果")
        } catch {
            #expect(error.localizedDescription.contains("第 \(line) 行"))
            #expect(!error.localizedDescription.contains(Sample.address))
        }
    }

    @Test func typedAttributesPreserveTheExactSuffix() throws {
        let suffix = "@tags(甲, 项目 A，乙)  @planned(+3d) @due(2028-02-29 23:59:58) "
            + "@defer(-2w) @estimate(2h) @flagged @done(2028-03-01T08:05)"
        let row = try TaskPaperFields("  " + Sample.address + "   " + suffix + " ", line: Sample.line)
        #expect(row.title == Sample.address && row.suffix == suffix)
        #expect(row.tags == ["甲", "项目 A", "乙"])
        #expect(row.planned == "+3d" && row.deferred == "-2w" && row.due == "2028-02-29 23:59:58")
        #expect(row.minutes == 2 * PlanClock.minutesPerHour && row.flagged && row.done)
        #expect(row.warnings.isEmpty)
        let plain = try TaskPaperFields(Sample.address, line: Sample.line)
        #expect(plain.title == Sample.address && plain.suffix.isEmpty && plain.warnings.isEmpty)
        #expect(!plain.done && !plain.flagged && plain.minutes == nil && plain.tags.isEmpty)
    }

    @Test func unknownAttributesStayOpaqueWithoutHidingKnownValues() throws {
        let suffix = Sample.repeats + " @estimate(30m) @owner(qa@example.invalid) @done"
        let row = try TaskPaperFields(Sample.prefix + suffix, line: Sample.line)
        #expect(row.suffix == suffix && row.done && row.minutes == 30)
        #expect(row.warnings.count == 2)
        #expect(row.warnings.allSatisfy { $0.contains("第 \(Sample.line) 行") && !$0.contains("qa@") })
        let again = try TaskPaperFields(row.title + " " + row.suffix, line: Sample.line)
        #expect(row == again)
    }

    @Test func calendarAndRelativeDatesAreStrictAndDoNotResolveAgainstTheClock() throws {
        for value in ["today", "tomorrow", "yesterday", "+1m", "-3d", "+2w", "2028-02-29", "2028-02-29T00:00"] {
            let row = try TaskPaperFields(Sample.prefix + "@planned(\(value))", line: Sample.line)
            #expect(row.planned == value)
        }
        for value in ["1900-02-29", "2027-02-29", "2028-04-31", "2028-00-01", "2028-01-00",
                      "2028-1-1", "2028-01-01T24:00", "2028-01-01 12:60", "2028-01-01 12:01:60",
                      "\(PlanPolicy.minYear - 1)-01-01", "\(PlanPolicy.maxYear + 1)-01-01",
                      "2028-01-01x", "+1000d", "+1", "3h", "tomorrow extra"] {
            reject(Sample.prefix + "@due(\(value))")
        }
        reject(Sample.prefix + "@done(2028-02-30)")
    }

    @Test func numbersTagsAndInputSizesHaveHardBounds() throws {
        let upper = PlanCapacitySettings.estimatedRange.upperBound
        let row = try TaskPaperFields(Sample.prefix + "@estimate(\(upper)m)", line: Sample.line)
        #expect(row.minutes == upper)
        for value in ["0m", "-1m", "1.5h", "2hours", "\(upper + 1)m", "\(upper)h", "\(Int.max)h", "1h30m", "10"] {
            reject(Sample.prefix + "@estimate(\(value))")
        }
        for list in ["A,,B", "A, ", ",A", "A,a", "é,e\u{301}", String(repeating: "字", count: PlanPolicy.maxFacet + 1),
                     (0...PlanPolicy.maxTags).map(String.init).joined(separator: ",")] {
            reject(Sample.prefix + "@tags(\(list))")
        }
        reject(String(repeating: "a", count: PlanPolicy.maxTitle + 1))
        reject(Sample.prefix + "@custom(" + String(repeating: "a", count: PlanPolicy.maxMarkdownLine) + ")")
        reject(Sample.prefix + (0...PlanPolicy.maxTags).map { "@field\($0)" }.joined(separator: " "))
    }

    @Test func malformedOrDuplicateSuffixFailsTheEntireLine() {
        for value in ["@flagged @flagged", "@done @DONE", "@tags(a) @tags(b)", "@due(2028-01-01) @due(today)",
                      "@done()", "@flagged(false)", "@planned", "@defer()", "@tags()", "@estimate(30m",
                      "@unknown(a(b))", "@unknown(a))", "@estimate(2h)ignored", "@done @", "@flagged@done",
                      "@unknown(a) more", "@due(today)\n@done", "@done\u{0}", "@tags(甲) @estimate(0m)"] {
            reject(Sample.address + " " + value)
        }
        reject("@flagged")
        reject(Sample.prefix, line: .zero)
    }
}
