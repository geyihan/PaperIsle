import Foundation
import IsleCore

/// Builds an isolated proposal. Creation, title collisions in the destination
/// library and authorization of each task remain the caller's responsibility.
struct ProjectTemplate: Sendable {
    static let example = """
    # {{项目名称}}实施方案

    ## 项目启动
    - [ ] 与{{客户名称}}确认实施范围（{{开始日期}}）
    - [ ] 核对环境和访问条件（{{开始日期+1d}}）

    ## 交付验收
    - [ ] 整理交付材料（{{开始日期+1w}}）
      - [ ] 汇总问题和处理结果
    - [ ] 与{{客户名称}}核对验收结果
    """
    static let variableHint = "可用 {{客户名称}}、{{项目名称}}、{{开始日期}}。用 {{开始日期+1d}} 或 {{开始日期-2w}} 推算日期，d、w、m 分别表示日、周、月。"

    struct Output: Identifiable, Sendable {
        let id: UUID
        let title: String
        let body: String
    }
    let id: UUID
    let version: Data
    let documents: [Output]

    private enum Page: String, CaseIterable {
        case plan = "实施方案", environment = "环境记录", issues = "问题清单"
        case acceptance = "验收记录", report = "交付报告"

        var sections: [String] {
            switch self {
            case .plan: []
            case .environment: ["环境与版本", "部署条件", "验证结果"]
            case .issues: ["待处理问题", "影响与负责人", "处理结果"]
            case .acceptance: ["验收范围", "验证记录", "验收结论"]
            case .report: ["交付范围", "已交付成果", "遗留事项与后续安排"]
            }
        }

        func title(customer: String, project: String) -> String {
            [customer, project, rawValue].joined(separator: Syntax.separator)
        }
    }

    private enum Syntax {
        static let customer = "客户名称", project = "项目名称", start = "开始日期"
        static let open = "{{", close = "}}", separator = " · "
        static let unsafe = CharacterSet(charactersIn: "@{}[]<>#*|~\u{0060}").union(PlanPolicy.singleLine)
        static let neutral = "名称"
        static let invalidName = Problem("客户与项目须为单行名称，不能包含路径、列表、链接、属性或模板标记。")
        static let invalidDate = Problem("项目日期无效、超出计划范围或在所选时区不存在。")
        static let variable = Problem("项目模板变量无效。请检查双花括号、变量名和日期偏移。")
        static let structure = Problem("替换名称会改变任务层级、完成状态或属性，请调整模板。")
        static let full = Problem("项目模板或展开后的实施方案过长，请缩短后重试。")
        static let components: Set<Calendar.Component> = [.era, .year, .month, .day]
        static let commonEra = 1
    }

    static func validateNames(customer: String, project: String) throws {
        for value in [customer, project] {
            guard value.utf8.count <= TemplatePolicy.maxNameBytes,
                  try Organization.folderName(value) == value else { throw Syntax.invalidName }
            let name = value.precomposedStringWithCompatibilityMapping
            guard try Organization.folderName(name) == name,
                  name.rangeOfCharacter(from: Syntax.unsafe) == nil,
                  !name.contains(Syntax.separator), !name.hasPrefix("."),
                  name.wholeMatch(of: #/(?:[-+]+|[0-9]+[.)])(?:\s.*)?/#) == nil else { throw Syntax.invalidName }
        }
        var titles = Set<String>()
        for page in Page.allCases {
            let title = page.title(customer: customer, project: project)
            try PlanPolicy.check(title, Syntax.project, limit: Policy.maxName)
            guard titles.insert(Organization.key(title)).inserted else { throw TemplatePolicy.duplicate }
        }
    }

    init(pattern: String, customer: String, project: String, start: Date, calendar: Calendar) throws {
        try Task.checkCancellation()
        try Self.validateNames(customer: customer, project: project)
        guard pattern.utf8.count <= TaskPaperDocument.inputLimit else { throw Syntax.full }
        try TemplatePattern(name: Page.plan.rawValue, body: pattern).validate()
        let dates = try CivilDates(start: start, zone: calendar.timeZone)
        let firstDay = try dates.string(for: Syntax.start)
        let plan = try Self.expand(pattern, customer: customer, project: project, dates: dates)
        var outputs = [Output]()
        for page in Page.allCases {
            try Task.checkCancellation()
            let title = page.title(customer: customer, project: project)
            let body: String
            if page == .plan {
                body = plan
            } else {
                let header = "# \(title)\n\n项目开始日期　\(firstDay)"
                body = ([header] + page.sections.map { "## \($0)" }).joined(separator: "\n\n")
            }
            try TemplatePattern(name: page.rawValue, title: title, body: body).validate()
            try MarkdownPolicy.validate(body)
            outputs.append(Output(id: UUID(), title: title, body: body))
        }
        id = UUID()
        version = SOPBinding.edition(pattern)
        documents = outputs
    }

    private static func expand(_ pattern: String, customer: String, project: String,
                               dates: CivilDates) throws -> String {
        var rest = pattern[...], body = "", neutral = ""
        var values = [String: String]()
        // A single pass never treats text supplied as a name as another token.
        while let start = rest.range(of: Syntax.open) {
            try Task.checkCancellation()
            let prefix = rest[..<start.lowerBound]
            guard !prefix.contains(Syntax.close),
                  let end = rest[start.upperBound...].range(of: Syntax.close) else { throw Syntax.variable }
            let field = String(rest[start.upperBound..<end.lowerBound])
            body += prefix
            neutral += prefix
            switch field {
            case Syntax.customer, Syntax.project:
                body += field == Syntax.customer ? customer : project
                neutral += Syntax.neutral
            default:
                let date = try values[field] ?? dates.string(for: field)
                values[field] = date
                body += date
                neutral += date
            }
            guard body.utf8.count <= TaskPaperDocument.inputLimit else { throw Syntax.full }
            rest = rest[end.upperBound...]
        }
        guard !rest.contains(Syntax.close) else { throw Syntax.variable }
        body += rest
        neutral += rest
        guard body.utf8.count <= TaskPaperDocument.inputLimit else { throw Syntax.full }
        let tree = try TaskPaperDocument(body, format: .markdown)
        let outline = try SOPOutline(body)
        guard tree.rows.count == outline.inspectionNodes.count else { throw Syntax.structure }
        // A name can complete a token in the surrounding template even when it
        // contains no markup itself, e.g. a single "x" inside a checkbox.
        if body != neutral {
            let safe = try TaskPaperDocument(neutral, format: .markdown)
            guard tree.rows.count == safe.rows.count, zip(tree.rows, safe.rows).allSatisfy({
                $0.line == $1.line && $0.depth == $1.depth && $0.heading == $1.heading &&
                $0.done == $1.done && $0.fields.suffix == $1.fields.suffix
            }) else { throw Syntax.structure }
        }
        return body
    }

    /// Add units to civil components, not elapsed seconds. The UTC calendar
    /// prevents DST normalization from moving an offset across midnight.
    private struct CivilDates {
        private let local: Calendar
        private let arithmetic: Calendar
        private let anchor: Date

        init(start: Date, zone: TimeZone) throws {
            guard start.timeIntervalSinceReferenceDate.isFinite, start > .distantPast, start < .distantFuture
            else { throw Syntax.invalidDate }
            var local = Calendar(identifier: .gregorian)
            local.timeZone = zone
            var utc = local
            utc.timeZone = .gmt
            let parts = local.dateComponents(Syntax.components, from: start)
            guard let anchor = utc.date(from: parts) else { throw Syntax.invalidDate }
            self.local = local
            arithmetic = utc
            self.anchor = anchor
        }

        func string(for field: String) throws -> String {
            guard field.hasPrefix(Syntax.start) else { throw Syntax.variable }
            let suffix = field.dropFirst(Syntax.start.count)
            let target: Date
            if suffix.isEmpty {
                target = anchor
            } else {
                guard let offset = suffix.wholeMatch(of: #/([+-][0-9]{1,3})([dwm])/#),
                      let amount = Int(offset.1) else { throw Syntax.variable }
                let unit: Calendar.Component = switch offset.2 {
                case "d": .day
                case "w": .weekOfYear
                default: .month
                }
                guard let shifted = arithmetic.date(byAdding: unit, value: amount, to: anchor)
                else { throw Syntax.invalidDate }
                target = shifted
            }
            let parts = arithmetic.dateComponents(Syntax.components, from: target)
            guard parts.era == Syntax.commonEra, let year = parts.year,
                  (PlanPolicy.minYear...PlanPolicy.maxYear).contains(year),
                  let month = parts.month, let day = parts.day,
                  let instant = local.date(from: parts),
                  local.dateComponents(Syntax.components, from: instant) == parts else { throw Syntax.invalidDate }
            return String(format: "%04d-%02d-%02d", locale: TemplatePolicy.locale, year, month, day)
        }
    }
}
