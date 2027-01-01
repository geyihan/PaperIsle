import Foundation
import IsleCore
import Testing

@Suite("MCP 绝对时间与毫秒边界")
struct MCPTimeTests {
    private enum Sample {
        static let offsets = [
            ("1900-01-01T00:00:00Z", "1900-01-01T00:00:00.000Z"),
            ("1970-01-01T00:00:00.1+00:00", "1970-01-01T00:00:00.100Z"),
            ("1999-12-31T22:10:00.01-02:30", "2000-01-01T00:40:00.010Z"),
            ("2024-03-01T00:00:00.034+05:45", "2024-02-29T18:15:00.034Z"),
            ("2024-02-29T17:05:59-14:00", "2024-03-01T07:05:59.000Z"),
            ("4000-12-31T23:59:59.999+14:00", "4000-12-31T09:59:59.999Z")
        ]
        static let invalid = [
            "", "0000-01-01T00:00:00Z", "1900-02-29T00:00:00Z", "2023-02-29T23:59:59Z",
            "2024-00-05T00:00:00Z", "2024-04-31T00:00:00Z", "2024-02-29T24:00:00Z",
            "2024-02-29T23:60:00Z", "2024-02-29T23:59:60Z", "2024-02-29T23:59:59",
            "2024-02-29", "2024-2-29T09:00:00Z", "2024-02-29 09:00:00Z", "２０２４-02-29T09:00:00Z",
            "2024-02-29T09:00:00Z\n", " 2024-02-29T09:00:00Z", "2024-02-29T09:00:00.1234Z",
            "2024-02-29T09:00:00+14:01", "2024-02-29T09:00:00-15:00",
            "2024-02-29T09:00:00+01:60", "2024-02-29T09:00:00+0800", "2024-02-29T09:00:00.123+00:000",
            "9999-12-31T23:59:59-01:00"
        ]
        static let boundary = "2025-01-01T00:00:00.000Z"
        static let previous = "2024-12-31T23:59:59.999Z"
        static let fraction: TimeInterval = 0.0002
        static let unusual: [TimeInterval] = [.nan, .infinity, -.infinity, .greatestFiniteMagnitude]
    }

    @Test("闰日、跨年、非整点时差和数值边界不依赖本机设置")
    func conversions() throws {
        for (input, canonical) in Sample.offsets {
            let instant = try MCPTime.parse(input)
            #expect(MCPTime.format(instant) == canonical)
            #expect(MCPTime.lowerBound(instant) == canonical)
            #expect(try MCPTime.parse(canonical) == instant)
        }
    }

    @Test("拒绝不完整时间、格式越界、无时区和不存在的日历日期")
    func strictSyntax() {
        for value in Sample.invalid {
            #expect(throws: Problem.self) { _ = try MCPTime.parse(value) }
        }
        for value in Sample.unusual {
            #expect(MCPTime.format(Date(timeIntervalSinceReferenceDate: value)).isEmpty)
        }
    }

    @Test("精确时间四舍五入，作为筛选下界的时间不向上跨日")
    func millisecondCarry() throws {
        let instant = try MCPTime.parse(Sample.boundary).addingTimeInterval(-Sample.fraction)
        #expect(MCPTime.format(instant) == Sample.boundary)
        #expect(MCPTime.lowerBound(instant) == Sample.previous)
        #expect(try MCPTime.parse(MCPTime.lowerBound(instant)) <= instant)
    }
}
