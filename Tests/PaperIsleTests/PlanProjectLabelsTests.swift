import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划中心项目路径显示")
struct PlanProjectLabelsTests {
    private let sample = PlanFacet(id: "spring", path: ["工作", "读书会", "春季", "筹备"])

    @Test("五种模式从路径组件取名，根级项目和本地项目保留原名")
    func displayModes() throws {
        let root = PlanFacet(id: "root", path: ["独立项目"])
        let local = try PlanFacet.local("甲 › 乙")
        let pair = PlanFacet(id: "pair", path: ["活动 › 春季", "开场"])
        let expected: [PlanProjectDisplay: String] = [
            .automatic: "春季 › 筹备", .project: "筹备", .folder: "春季",
            .lastThree: "读书会 › 春季 › 筹备", .full: sample.fullName
        ]
        #expect(PlanProjectLabels().label(for: sample) == expected[.automatic])
        for mode in PlanProjectDisplay.allCases {
            let labels = try PlanProjectLabels(projects: [sample, root, local, pair], display: mode)
            #expect(labels.label(for: sample) == expected[mode])
            #expect(labels.fullLabel(for: sample) == sample.fullName)
            #expect(labels.label(for: root) == root.name)
            #expect(labels.label(for: local) == local.name)
            if mode == .folder { #expect(labels.label(for: pair) == "活动 › 春季") }
            if mode == .lastThree { #expect(labels.label(for: pair) == pair.fullName) }
        }
    }

    @Test("自动模式只为重名项补足上游路径，短路径与重复任务保持独立")
    func shortestSuffix() throws {
        let other = PlanFacet(id: "art", path: ["工作", "画展", "春季", "筹备"])
        let deeper = PlanFacet(id: "private", path: ["生活", "画展", "春季", "筹备"])
        let short = PlanFacet(id: "short", path: ["春季", "筹备"])
        let single = PlanFacet(id: "summer", path: ["工作", "读书会", "夏季", "筹备"])
        let projects = [sample, sample, other, deeper, short, single, single]
        let labels = try PlanProjectLabels(projects: projects, display: .automatic)
        #expect(labels.label(for: sample) == "读书会 › 春季 › 筹备")
        #expect(labels.label(for: other) == other.fullName)
        #expect(labels.label(for: deeper) == deeper.fullName)
        #expect(labels.label(for: short) == short.fullName)
        #expect(labels.label(for: single) == "夏季 › 筹备")
        let names = try PlanProjectLabels(projects: projects, display: .project)
        #expect(names.label(for: sample) == names.label(for: other))
    }

    @Test("同路径项目按标识稳定编号，不泄露标识，不占用原有路径")
    func samePath() throws {
        let a = PlanFacet(id: "private_a", path: ["春季", "筹备"])
        let b = PlanFacet(id: "private_b", path: a.path)
        let reserved = PlanFacet(id: "private_c", path: ["春季", "筹备（1）"])
        for mode in PlanProjectDisplay.allCases {
            let labels = try PlanProjectLabels(projects: [b, a, a], display: mode)
            let reordered = try PlanProjectLabels(projects: [a, b], display: mode)
            #expect(labels.fullLabel(for: a) == "春季 › 筹备（1）")
            #expect(labels.fullLabel(for: b) == "春季 › 筹备（2）")
            for item in [a, b] {
                #expect(labels.label(for: item) == reordered.label(for: item))
                #expect(!labels.label(for: item).contains(item.id))
            }
            #expect(labels.label(for: a) != labels.label(for: b))
        }
        let labels = try PlanProjectLabels(projects: [a, b, reserved], display: .automatic)
        #expect(labels.label(for: reserved) == reserved.fullName)
        #expect(Set([a, b, reserved].map { labels.label(for: $0) }).count == 3)
    }

    @Test("深度上限的相同后缀需补到根级，拒绝冲突标识与异常路径")
    func boundaries() throws {
        let tail = Array(repeating: "层", count: PlanPolicy.maxDepth - 1)
        let a = PlanFacet(id: "a", path: ["甲"] + tail)
        let b = PlanFacet(id: "b", path: ["乙"] + tail)
        let labels = try PlanProjectLabels(projects: [a, b], display: .automatic)
        #expect(labels.label(for: a) == a.fullName)
        #expect(labels.label(for: b) == b.fullName)
        let invalid: [PlanFacet] = [
            .init(id: "a", path: b.path), .init(id: "", path: ["项目"]),
            .init(id: "bad.id", path: ["项目"]), .init(id: "bad", path: []),
            .init(id: "bad", path: ["", "阶段"]), .init(id: "bad", path: ["两\n行"]),
            .init(id: "bad", path: a.path + ["超深"]),
            .init(id: "bad", path: [String(repeating: "字", count: PlanPolicy.maxFacet + 1)])
        ]
        for facet in invalid {
            #expect(throws: Problem.self) { try PlanProjectLabels(projects: [a, facet], display: .project) }
        }
        let over = Array(repeating: a, count: PlanPolicy.maxItems + 1)
        #expect(throws: Problem.self) { try PlanProjectLabels(projects: over, display: .automatic) }
    }

    @Test("一万项同名阶段只扩展到足以区分的层级，调换任务顺序不改变显示")
    func largeProjectSet() throws {
        let projects = (0..<OmniCatalog.maxProjects).map { index in
            PlanFacet(id: "project_\(index)", path: ["工作", "分馆\(index)", "春季", "筹备"])
        }
        let labels = try PlanProjectLabels(projects: projects, display: .automatic)
        let reordered = try PlanProjectLabels(projects: projects.reversed(), display: .automatic)
        let titles = projects.map { labels.label(for: $0) }
        #expect(Set(titles).count == projects.count)
        #expect(titles.first == "分馆0 › 春季 › 筹备")
        #expect(titles == projects.map { reordered.label(for: $0) })
    }

    @Test("取消后不返回不完整的名称索引")
    func cancellation() async {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PlanProjectLabels(projects: [], display: .automatic)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
