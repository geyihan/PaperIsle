import Darwin
import Foundation
import IsleCore
import OSLog

enum SummaryEngine {
    private enum Limits {
        static let promptBytes = 64 * 1024
        static let citationCount = Policy.maxFiles * Policy.pointsPerSource
        static let locator = 64
        static let poll: Duration = .milliseconds(100)
        static let grace: Duration = .milliseconds(300)
        static let privateMode = 0o700
        static let directoryPrefix = "PaperIsle-Summary-"
        static let stdin = "input", schema = "schema.json", output = "output.json"
        static let tooling = ["shell_tool", "shell_snapshot", "plugins", "apps"]
        static let environmentKeys = ["HOME", "TMPDIR", "PATH", "LANG", "LC_ALL", "CODEX_HOME"]
        static let badText = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
        static let separator = "\n\n"
    }

    private static let malformed = Problem("摘要格式或引用无效，请核对材料后重试。")
    private static let unavailable = Problem("找不到可执行的 Codex CLI。请安装 Codex，或配置 \(Policy.customCLIKey) 的绝对路径。")
    private static let timeoutIssue = Problem("Codex 摘要超时，原文未改动。")
    private static let log = Logger(subsystem: Policy.subsystem, category: "summary")

    /// The displayed string is the exact stdin sent to the child process. Use
    /// single-line excerpts so document text cannot introduce a new citation.
    static func preview(_ doc: Document) throws -> String {
        var rows = [String]()
        func append(_ source: String, _ position: String, _ text: String) throws {
            let file = try source.checked("来源", limit: Policy.maxFileName)
            let location = try position.checked("位置", limit: Limits.locator)
            let raw = text.clean
            guard !raw.isEmpty, raw.utf8.count <= Policy.maxRecord,
                  raw.rangeOfCharacter(from: Limits.badText) == nil else { throw malformed }
            let excerpt = raw.prefix(Policy.excerptLength)
            let collapsed = excerpt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let suffix = excerpt.endIndex == raw.endIndex ? "" : "…"
            rows.append("[\(rows.count + 1)] \(file) · \(location)\n\(collapsed)\(suffix)")
        }

        guard doc.sources.count <= Policy.maxFiles else { throw malformed }
        // Plain text imports must contain readable content. PDFs, images and
        // Office attachments may be valid without it. OCR stays on this Mac.
        let readable = doc.sources.filter { !$0.segments.isEmpty || $0.attachmentKind == .text }
        if readable.isEmpty {
            guard doc.body.utf8.count <= Policy.maxRecord, doc.body.count <= Policy.maxNote else { throw malformed }
            for (index, line) in doc.body.components(separatedBy: "\n").enumerated() where !line.clean.isEmpty {
                try append("笔记正文", "第 \(index + 1) 行", line)
                if rows.count == Policy.pointsPerSource { break }
            }
        } else {
            for source in readable {
                guard !source.segments.isEmpty else { throw malformed }
                for segment in source.segments.prefix(Policy.pointsPerSource) {
                    try append(source.name, segment.locator, segment.text)
                }
            }
        }
        guard !rows.isEmpty else { throw Problem("没有可供摘要的正文。") }
        let prompt = ([Policy.prompt] + rows).joined(separator: Limits.separator)
        _ = try references(prompt)
        return prompt
    }

    private static func references(_ prompt: String) throws -> [String] {
        guard prompt.utf8.count <= Limits.promptBytes,
              prompt.rangeOfCharacter(from: Limits.badText) == nil else { throw malformed }
        let rows = prompt.components(separatedBy: Limits.separator)
        guard rows.first == Policy.prompt, (1...Limits.citationCount).contains(rows.count - 1) else { throw malformed }
        return try rows.dropFirst().enumerated().map { index, row in
            let lines = row.components(separatedBy: "\n")
            let prefix = "[\(index + 1)] "
            guard lines.count == 2, lines[0].hasPrefix(prefix), lines[0].count > prefix.count,
                  !lines[1].clean.isEmpty, lines[1].count <= Policy.excerptLength + 1 else { throw malformed }
            return String(lines[0].dropFirst(prefix.count))
        }
    }

    private struct Reply: Decodable {
        let summary: String
        let citations: [Int]
    }

    static func markdown(_ data: Data, prompt: String) throws -> String {
        let labels = try references(prompt)
        guard !data.isEmpty, data.count <= Policy.maxReply,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["summary", "citations"],
              let reply = try? JSONDecoder().decode(Reply.self, from: data),
              !reply.citations.isEmpty,
              reply.citations.count <= labels.count,
              Set(reply.citations).count == reply.citations.count,
              reply.citations.allSatisfy({ (1...labels.count).contains($0) }),
              !reply.summary.clean.isEmpty, reply.summary.count <= Policy.maxSummary,
              reply.summary.rangeOfCharacter(from: Limits.badText) == nil else { throw malformed }
        // Keep generated prose and filenames literal when opened in Markdown viewers.
        func escape(_ input: String) -> String {
            input.reduce(into: "") { result, char in
                if #"\[]<>"#.contains(char) { result.append("\\") }
                result.append(char)
            }
        }
        let body = reply.summary.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let sources = reply.citations.map { "- [\($0)] " + escape(labels[$0 - 1]) }.joined(separator: "\n")
        return "## 摘要\n\n\(escape(body))\n\n### 引用摘录\n\n\(sources)"
    }

    static func executable() throws -> URL {
        if let custom = ProcessInfo.processInfo.environment[Policy.customCLIKey] {
            guard custom.hasPrefix("/"), custom.utf8.count < Int(PATH_MAX),
                  custom.rangeOfCharacter(from: .controlCharacters) == nil else { throw unavailable }
            return URL(fileURLWithPath: custom)
        }
        let fm = FileManager.default
        let folders = fm.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        for path in Policy.cliLocations {
            for folder in folders {
                let file = folder.appending(path: path)
                if fm.isExecutableFile(atPath: file.path) { return file }
            }
        }
        throw unavailable
    }

    static func generate(_ prompt: String) async throws -> String {
        try await run(prompt, executable: executable(), timeout: Policy.aiTimeout)
    }

    /// Kept separate from executable discovery for offline process tests.
    static func run(_ prompt: String, executable: URL, timeout: TimeInterval) async throws -> String {
        try Task.checkCancellation()
        let labels = try references(prompt)
        let fm = FileManager.default
        guard timeout.isFinite, timeout > 0, timeout <= Policy.aiTimeout, executable.isFileURL,
              fm.isExecutableFile(atPath: executable.path),
              (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw unavailable }

        let directory = fm.temporaryDirectory.appending(path: Limits.directoryPrefix + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: Limits.privateMode])
        defer {
            do { try fm.removeItem(at: directory) }
            catch { log.error("Summary staging cleanup failed") }
        }

        let schema = directory.appending(path: Limits.schema)
        let input = directory.appending(path: Limits.stdin)
        let output = directory.appending(path: Limits.output)
        try Data(Policy.cliContract.utf8).write(to: schema, options: .withoutOverwriting)
        // An unlinked file avoids a blocking pipe write when the CLI fails to read stdin.
        try Data(prompt.utf8).write(to: input, options: .withoutOverwriting)
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        try fm.removeItem(at: input)

        let process = Process()
        process.executableURL = executable
        process.arguments = Policy.cliArguments + Limits.tooling.flatMap { ["--disable", $0] } +
            ["--output-schema", schema.path, "--output-last-message", output.path, "-"]
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.filter { Limits.environmentKeys.contains($0.key) }
        process.standardInput = handle
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        log.info("Starting summary for \(labels.count) excerpts")
        do {
            try process.run()
            while process.isRunning {
                try Task.checkCancellation()
                guard clock.now < deadline else { throw timeoutIssue }
                try await Task.sleep(for: Limits.poll)
            }
            try Task.checkCancellation()
            guard process.terminationStatus == 0 else {
                throw Problem("Codex 未完成摘要。请检查 CLI 版本、登录、网络和可用额度。")
            }
            let result = try markdown(readReply(output), prompt: prompt)
            log.info("Summary validated")
            return result
        } catch {
            if process.isRunning {
                process.terminate()
                _ = await Task.detached { try? await Task.sleep(for: Limits.grace) }.value
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            log.error("Summary failed or cancelled")
            throw error
        }
    }

    private static func readReply(_ file: URL) throws -> Data {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw malformed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_nlink == 1, metadata.st_size > 0, metadata.st_size <= Policy.maxReply,
              let bytes = try handle.read(upToCount: Policy.maxReply + 1),
              bytes.count == metadata.st_size else { throw malformed }
        return bytes
    }
}
