import Foundation
import IsleCore

enum ReportWritingScope: Sendable {
    case day, week

    init?(calendar scope: PlanScope) {
        switch scope {
        case .day: self = .day
        case .week: self = .week
        case .month, .review, .unscheduled: return nil
        }
    }

    var context: AppleWritingContext {
        switch self {
        case .day: .reportDay
        case .week: .reportWeek
        }
    }
}

/// An in-flight preparation and its writing sheet share one preview identity.
/// Neither a new consent nor an identical title authorizes a different preview.
struct ReportWritingTicket: Identifiable, Sendable {
    let id = UUID()
    let scope: ReportWritingScope
    private let preview: UUID
    private let sources: CustomerSources?
    private let zone = TimeZone.current

    init(scope: ReportWritingScope, preview: UUID?, sources: CustomerSources?,
         consent: CustomerReportConsent) throws {
        guard let preview, consent.allows(sources, preview: preview) else { throw AppleWritingUI.stale }
        self.scope = scope
        self.preview = preview
        self.sources = sources
    }

    func matches(preview: UUID?, sources: CustomerSources?, consent: CustomerReportConsent) -> Bool {
        self.preview == preview && self.sources == sources && zone == TimeZone.current &&
            consent.allows(sources, preview: preview)
    }
}

struct ReportWritingRequest: Identifiable, Sendable {
    let ticket: ReportWritingTicket
    let text: String
    var id: UUID { ticket.id }

    init(ticket: ReportWritingTicket, text: String) throws {
        try AppleWritingPolicy.validateInput(text)
        self.ticket = ticket
        self.text = text
    }

    /// Treat the result as untrusted plain text. Only the original, locally
    /// generated title and paragraph boundaries become Markdown structure.
    func applying(_ result: String, to original: PlanReport, preview: UUID?,
                  sources: CustomerSources?, consent: CustomerReportConsent) throws -> PlanReport {
        guard ticket.matches(preview: preview, sources: sources, consent: consent) else {
            throw AppleWritingUI.stale
        }
        try AppleWritingPolicy.validateResult(result, context: ticket.scope.context)
        guard !result.clean.utf8.elementsEqual(text.clean.utf8) else { throw AppleWritingUI.unchanged }
        return try Self.render(result, to: original)
    }

    static func render(_ result: String, to original: PlanReport) throws -> PlanReport {
        try AppleWritingPolicy.validateInput(result)
        var writer = PlanReport.Writer()
        var previousLine = false
        var hasBody = false
        var first = true
        for line in result.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            try Task.checkCancellation()
            let body = String(line).clean
            if body.isEmpty {
                previousLine = false
                continue
            }
            // The initial material includes the report title. A rewrite can
            // leave it intact, but the export already supplies that heading.
            if first {
                first = false
                if body == original.title || body == PlanReport.Format.heading + original.title { continue }
            }
            try writer.append(previousLine ? Self.lineBreak : PlanReport.Format.paragraph)
            try writer.append(ClippingMarkdown.literal(body))
            hasBody = true
            previousLine = true
        }
        guard hasBody else { throw AppleWritingUI.invalid }
        return try writer.finish(title: original.title)
    }

    private static let lineBreak = "  \n"
}

/// Only explicitly selected report fields go into the plain-text material.
/// Avoid constructing an unrestricted export and then trying to remove secrets.
struct ReportWritingMaterial: Sendable {
    private enum Copy {
        static let large = Problem("写作素材超过 \(AppleWritingPolicy.maxInput) 字或容量限制。请减少附加内容或缩小报告范围。")
        static let empty = Problem("当前报告没有可整理的写作素材。")
    }

    private var text = ""
    private var count = 0

    mutating func append(_ line: String) throws {
        try Task.checkCancellation()
        guard line.utf8.count <= AppleWritingPolicy.maxBytes else { throw Copy.large }
        guard line.rangeOfCharacter(from: PlanPolicy.multiline) == nil else { throw AppleWritingUI.invalid }
        let value = line.clean
        guard !value.isEmpty else { return }
        let separator = text.isEmpty ? "" : PlanReport.Format.newline
        let next = count + separator.count + value.count
        guard next <= AppleWritingPolicy.maxInput,
              text.utf8.count + separator.utf8.count + value.utf8.count <= AppleWritingPolicy.maxBytes
        else { throw Copy.large }
        text += separator
        text += value
        count = next
    }

    func finish() throws -> String {
        try Task.checkCancellation()
        guard !text.isEmpty else { throw Copy.empty }
        try AppleWritingPolicy.validateInput(text)
        return text
    }
}
