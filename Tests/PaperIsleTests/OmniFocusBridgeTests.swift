import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 4 本机脚本适配器")
struct OmniFocusBridgeTests {
    private enum Fixture {
        static let title = "'); throw Error('外部文本只是数据'); //"
        static let due = Date(timeIntervalSince1970: 1_900_000_000)
        static let request = TaskSubmission(title: title, note: "引用\npaperisle://task/测试",
                                            project: "交付", tags: ["核对", "查收"], due: due)
        static let timeout: Duration = .milliseconds(150)
        static let ambiguousCreations = [
            #"{"failure":"project","id":null}"#,
            #"{"failure":"tag","extra":true}"#,
            #"{"failure":"project","failure":"partial"}"#,
            #"{"failure":"tag","failure":"tag"}"#,
            #"{"id":"created","failure":null}"#,
            #"{"id":"created","unknown":"value"}"#,
            #"{"id":"created","id":"other"}"#,
            #"{"id":"created.1"}"#
        ]

        // Only the dictionary-shaped double exists here. The real Application()
        // entry point is intentionally absent. Use the actual stdin / JSON / JXA path.
        static let mock = OmniFocusScript.program + #"""

        function run() {
            const input = readRequest()
            let pushed = false
            const target = {
                push: task => {
                    if (pushed) throw Error()
                    pushed = true
                }
            }
            const collection = {
                whose: query => () => {
                    const row = {
                        name: () => query.name,
                        tasks: target,
                        dropped: () => query.name === '放弃',
                        completed: () => query.name === '已完成',
                        effectivelyHidden: () => query.name === '隐藏'
                    }
                    if (query.name === '重名') return [row, row]
                    if (query.name === '不存在') return []
                    if (query.name === 'case') return [{name: () => 'CASE'}]
                    return [row]
                }
            }
            const doc = {
                id: () => 'synthetic',
                inboxTasks: [],
                flattenedTags: collection,
                flattenedProjects: collection,
                tasks: {
                    byId: id => ({
                        exists: () => id !== 'gone',
                        dropped: () => id === 'abandoned',
                        completed: () => id === 'done'
                    })
                }
            }
            const app = {
                defaultDocument: doc,
                Task: fields => ({
                    tags: [],
                    id: function() {
                        if (pushed && fields.name === "'); throw Error('外部文本只是数据'); //" &&
                            fields.note === '引用\npaperisle://task/测试' &&
                            fields.dueDate.getTime() === 1900000000000 &&
                            this.tags.join('|') === '核对|查收') return 'project-ok'
                        if (doc.inboxTasks.length === 1 && !pushed && this.tags.length === 0 &&
                            fields.dueDate === undefined && fields.note.length > 0) return 'inbox-ok'
                        throw Error()
                    }
                }),
                add: (tags, to) => {
                    if (!pushed) throw Error()
                    tags.forEach(tag => to.to.push(tag.name()))
                }
            }
            return JSON.stringify(dispatchRequest(input, () => app))
        }
        """#
    }

    private var mock: OmniFocusBridge {
        OmniFocusBridge { try OmniFocusScript.run($0, source: Fixture.mock) }
    }

    @Test("隔离脚本按指定项目创建，保留引号、多行备注、日期与标签顺序")
    func project() async throws {
        #expect(!Fixture.mock.contains("Application("))
        let receipt = try await mock.create(Fixture.request)
        #expect(receipt.id == "project-ok")
    }

    @Test("未指定项目、日期和标签时只写收件箱，支持较长中文输入")
    func inbox() async throws {
        let request = TaskSubmission(title: Fixture.title, note: String(repeating: "中", count: TaskLinkPolicy.maxNote),
                                     project: nil, tags: [], due: nil)
        let receipt = try await mock.create(request)
        #expect(receipt.id == "inbox-ok")
    }

    @Test("缺失、大小写不同、同名、已结束的项目及无效标签在写入前拒绝")
    func lookupFailures() async {
        let invalid: [(String?, [String])] = [
            ("不存在", []), ("case", []), ("重名", []), ("已完成", []), ("放弃", []),
            ("交付", ["核对", "隐藏"]), (nil, ["重名"]), (nil, ["不存在"])
        ]
        for (project, tags) in invalid {
            let request = TaskSubmission(title: Fixture.title, note: "原文", project: project, tags: tags, due: nil)
            await #expect(throws: TaskNotCreated.self) { try await mock.create(request) }
        }
    }

    @Test("仅按标识读取任务，未完成、已完成、已放弃、未找到互不混淆")
    func allStates() async throws {
        let ids = ["__proto__", "done", "abandoned", "gone"]
        let result = try await mock.statuses(ids)
        #expect(result == ["__proto__": .open, "done": .completed, "abandoned": .dropped, "gone": .missing])
    }

    @Test("状态查询拒绝空、重复、越界和非法标识，不进入脚本")
    func malformedInput() async {
        let bridge = OmniFocusBridge { _ in
            Issue.record("输入未通过校验时不应运行脚本")
            return Data()
        }
        let tooMany = (0...TaskLinkPolicy.maxPerDocument).map(String.init)
        for ids in [[], ["a", "a"], ["a/other"], tooMany] {
            await #expect(throws: Problem.self) { try await bridge.statuses(ids) }
        }
        let invalid = TaskSubmission(title: " ", note: "原文", project: nil, tags: [], due: nil)
        await #expect(throws: TaskNotCreated.self) { try await bridge.create(invalid) }
    }

    @Test("未获自动化授权与写入后结果未知分开处理，错误不包含外部原文")
    func failures() async {
        let denied = OmniFocusBridge { _ in Data(#"{"failure":"permission"}"#.utf8) }
        await #expect(throws: TaskNotCreated.self) { try await denied.create(Fixture.request) }
        for reply in [#"{"failure":"partial"}"#, #"{"id":"bad:id"}"#, #"{"id":"x","failure":"tag"}"#, Fixture.title] {
            let bridge = OmniFocusBridge { _ in Data(reply.utf8) }
            do {
                _ = try await bridge.create(Fixture.request)
                Issue.record("错误回执不得视为成功")
            } catch {
                #expect(error is Problem)
                #expect(!error.localizedDescription.contains(Fixture.title))
            }
        }
    }

    @MainActor @Test("普通文档创建的歧义回执不得删除占位或绑定未核实标识", arguments: Fixture.ambiguousCreations)
    func ambiguousCreationRetainsReservation(_ response: String) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let doc = Document(title: Fixture.title, body: Fixture.title)
        let library = Library(id: UUID(), name: Fixture.title, revision: UUID(), root: home, documents: [doc])
        let draft = TaskDraft(entry: Entry(library: library, mode: .readOnly, doc: doc), anchor: nil)
        let store = TaskLinkStore(home: home)
        let bridge = OmniFocusBridge { _ in Data(response.utf8) }
        let transfer = TaskTransfer(store: store, destination: bridge, canAccess: { true })
        await #expect(throws: Problem.self) { try await transfer.submit(draft) }
        let record = try #require(store.items.first)
        #expect(record.id == draft.route.id && record.remoteID == nil)
        #expect(TaskLinkStore(home: home).items == [record])
    }

    @Test("任务状态缺失、重复、越界及非法枚举不得覆盖旧状态")
    func badStatusReply() async {
        for reply in [
            #"{"items":[{"id":"a","status":"open"}]}"#,
            #"{"items":[{"id":"a","status":"open"},{"id":"a","status":"completed"}]}"#,
            #"{"items":[{"id":"a","status":"open"},{"id":"c","status":"missing"}]}"#,
            #"{"items":[{"id":"a","status":"open"},{"id":"b","status":"unknown"}]}"#
        ] {
            let bridge = OmniFocusBridge { _ in Data(reply.utf8) }
            await #expect(throws: Problem.self) { try await bridge.statuses(["a", "b"]) }
        }
    }

    @Test("隔离进程超时退出，超大返回值拒绝")
    func bounds() {
        let input = Data("{}".utf8)
        #expect(throws: Problem.self) {
            try OmniFocusScript.run(input, source: "function run(){while(true){}}", timeout: Fixture.timeout)
        }
        #expect(throws: Problem.self) {
            try OmniFocusScript.run(input, source: "function run(){return 'x'.repeat(65536)}")
        }
    }
}
