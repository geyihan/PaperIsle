import Darwin
import Foundation
import IsleCore
import OSLog

enum OmniFocusScript {
    static let bundleID = "com.omnigroup.OmniFocus4"
    static let log = Logger(subsystem: Policy.subsystem, category: "omnifocus-bridge")
    static let inputLimit = 64 * 1024, outputLimit = 32 * 1024
    static let uncertain = Problem("无法确认任务是否完整创建。请先在 OmniFocus 核对任务和标签，避免重复创建。")
    static let unreadable = Problem("未能读取全部任务状态。请检查 OmniFocus 后重新刷新。")
    private static let runner = URL(filePath: "/usr/bin/osascript")
    private static let timeout: Duration = .seconds(60)
    private static let grace: DispatchTimeInterval = .milliseconds(200)
    private static let pause: TimeInterval = 0.01
    private static let chunk = 4096

    // The document's "tasks" element supports direct lookup by ID. Never fetch
    // the entire task list or treat a failed database connection as a deletion.
    static let program = #"""
    ObjC.import('Foundation')
    function readRequest() {
        const data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
        return JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding)))
    }
    function unique(collection, name) {
        const candidates = collection.whose({name: name})()
        const exact = candidates.filter(item => item.name() === name)
        return exact.length === 1 ? exact[0] : null
    }
    function status(doc, id) {
        const task = doc.tasks.byId(id)
        const found = task.exists()
        if (found === false) return {id: id, status: 'missing'}
        if (found !== true) throw Error()
        const dropped = task.dropped(), completed = task.completed()
        if (typeof dropped !== 'boolean' || typeof completed !== 'boolean') throw Error()
        return {id: id, status: dropped ? 'dropped' : completed ? 'completed' : 'open'}
    }
    function dispatchRequest(input, getApp) {
        let writing = false
        try {
            const app = getApp()
            const doc = app.defaultDocument
            if (!doc.id()) return {failure: 'unavailable'}
            if (input.operation === 'statuses') return {items: input.ids.map(id => status(doc, id))}
            if (input.operation !== 'create') return {failure: 'unavailable'}
            let target = doc.inboxTasks
            if (input.project !== undefined) {
                const project = unique(doc.flattenedProjects, input.project)
                if (!project || project.dropped() !== false || project.completed() !== false) return {failure: 'project'}
                target = project.tasks
            }
            const tags = input.tags.map(name => unique(doc.flattenedTags, name))
            if (tags.some(tag => !tag || tag.effectivelyHidden() !== false)) return {failure: 'tag'}
            const fields = {name: input.title, note: input.note}
            if (input.due !== undefined) fields.dueDate = new Date(input.due)
            const task = app.Task(fields)
            writing = true
            target.push(task)
            if (tags.length) app.add(tags, {to: task.tags})
            return {id: task.id()}
        } catch (error) {
            if (writing) return {failure: 'partial'}
            return {failure: error.errorNumber === -1743 ? 'permission' : 'unavailable'}
        }
    }
    """#

    static let source = program + """

    function run() {
        return JSON.stringify(dispatchRequest(readRequest(), () => Application('\(bundleID)')))
    }
    """

    /// Static JXA code is the only script argument. Task text and identifiers
    /// travel in an anonymous pipe. Ignore stderr as it may include source text.
    static func run(_ input: Data, source: String = source, timeout: Duration = timeout,
                    outputLimit: Int = outputLimit) throws -> Data {
        let failed = TaskNotCreated("未能启动系统自动化脚本，请检查本机权限。")
        guard !input.isEmpty, input.count <= inputLimit else { throw failed }
        let stdin = Pipe(), stdout = Pipe()
        let writer = stdin.fileHandleForWriting, reader = stdout.fileHandleForReading
        defer { try? writer.close(); try? reader.close() }
        let writeFD = writer.fileDescriptor, readFD = reader.fileDescriptor
        guard fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writeFD, F_SETFL, O_NONBLOCK) == 0,
              fcntl(readFD, F_SETFL, O_NONBLOCK) == 0 else { throw failed }
        let process = Process()
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        process.executableURL = runner
        process.arguments = ["-l", "JavaScript", "-e", source]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw failed }
        defer {
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + grace) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + grace)
                }
            }
        }
        let deadline = ContinuousClock.now + timeout
        var offset = 0, output = Data()
        var buffer = [UInt8](repeating: 0, count: chunk)
        while ContinuousClock.now < deadline {
            if offset < input.count {
                let written = input.withUnsafeBytes { raw in
                    write(writeFD, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                }
                if written > 0 {
                    offset += written
                    if offset == input.count { try writer.close() }
                } else if errno != EAGAIN && errno != EINTR { throw failed }
            }
            let count = read(readFD, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= outputLimit else { throw uncertain }
                output.append(contentsOf: buffer.prefix(count))
            } else if count == 0, !process.isRunning {
                guard process.terminationStatus == EXIT_SUCCESS, offset == input.count else { throw uncertain }
                return output
            } else {
                guard count == 0 || errno == EAGAIN || errno == EINTR else { throw uncertain }
                Thread.sleep(forTimeInterval: pause)
            }
        }
        throw Problem("OmniFocus 响应超时。请先在 OmniFocus 中核对任务，避免重复创建。")
    }
}
