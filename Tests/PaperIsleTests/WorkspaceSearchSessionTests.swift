import Foundation
import Testing
@testable import PaperIsle

@MainActor
@Suite("搜索请求生命周期", .timeLimit(.minutes(1)))
struct WorkspaceSearchSessionTests {
    private let intent = WorkspaceSearchSession.Intent(preferred: nil, afterInlineEdit: false, restoring: nil)

    @Test("旧任务迟到的完成回调不会覆盖或消费新请求")
    func staleCompletion() async {
        let session = WorkspaceSearchSession()
        await withCheckedContinuation { done in
            session.begin(intent) { old in
                session.begin(intent) { next in
                    #expect(session.busy && session.isCurrent(next))
                    #expect(session.finish(next))
                    #expect(!session.finish(next))
                    done.resume()
                }
                #expect(Task.isCancelled)
                #expect(session.requestSubmit())
                #expect(!session.finish(old))
                #expect(session.busy && !session.isCurrent(old))
            }
        }
        #expect(!session.busy && session.pendingIntent == nil)
    }

    @Test("不同查询不会继承回车，提前返回也能结束忙碌")
    func replacement() async {
        let session = WorkspaceSearchSession()
        await withCheckedContinuation { done in
            session.begin(intent) { _ in Issue.record("已取消的查询被执行") }
            #expect(session.requestSubmit())
            session.begin(intent) { id in
                #expect(!session.finish(id))
                session.begin(intent) { _ in done.resume() }
            }
        }
        #expect(!session.busy && !session.requestSubmit())
    }

    @Test("取消请求会清除等待期间的提交")
    func cancel() {
        let session = WorkspaceSearchSession()
        #expect(!session.requestSubmit())
        session.begin(intent) { _ in Issue.record("取消后仍发布结果") }
        #expect(session.requestSubmit())
        session.cancel()
        session.cancel()
        #expect(!session.busy && session.pendingIntent == nil)
        #expect(!session.requestSubmit())
    }
}
