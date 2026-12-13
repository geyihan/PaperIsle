import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TopicRunnerTests {
    private enum Fixture {
        static let timeout: TimeInterval = 5
        static let mode = 0o700
        static let success = #"printf '%s' '{"title":"对比","points":[{"text":"各有侧重","citations":[1,2]}]}' > "$dest""#
        static let start = #"""
        #!/bin/sh
        set -eu
        pwd > "$0.stage"
        printf '%s\n' "$@" > "$0.args"
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --output-last-message) shift; dest="$1" ;;
                --output-schema) shift; /bin/cat "$1" > "$0.schema" ;;
            esac
            shift
        done
        /bin/cat > "$0.prompt"
        """#
    }

    /// The executable and captures live outside the runner's working directory.
    /// No test performs CLI discovery, reads a real library or contacts a model.
    private func withCLI(_ command: String, test: (TopicPreview, URL) async throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: Fixture.mode])
        defer { try? fm.removeItem(at: root) }
        let cli = root.appending(path: "fixture")
        try Data((Fixture.start + "\n" + command).utf8).write(to: cli, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: Fixture.mode], ofItemAtPath: cli.path)
        let notes = [Document(title: "设计", body: "重视结构"), Document(title: "评审", body: "关注可读性")]
        let library = Library(id: UUID(), name: "测试", revision: UUID(), root: root, documents: notes)
        let selection = try TopicSelection(shelf: Shelf(library: library, mode: .readOnly), ids: Set(notes.map(\.id)))
        let preview = try TopicPreview(selection: selection, focus: "比较侧重点", includeNotes: false)
        try await test(preview, cli)
        let stage = cli.appendingPathExtension("stage")
        if fm.fileExists(atPath: stage.path) {
            let path = try String(contentsOf: stage, encoding: .utf8).clean
            #expect(!path.isEmpty && !fm.fileExists(atPath: path))
        }
    }

    @Test func sendsOnlyPreviewOverStdinAndChecksTheTopicSchema() async throws {
        try await withCLI(Fixture.success) { preview, cli in
            let report = try await TopicEngine.run(preview, executable: cli, timeout: Fixture.timeout)
            #expect(report.title == "对比")
            #expect(report.citations.map(\.id) == [1, 2])
            #expect(try Data(contentsOf: cli.appendingPathExtension("prompt")) == Data(preview.prompt.utf8))
            #expect(try Data(contentsOf: cli.appendingPathExtension("schema")) == Data(TopicReport.schema.utf8))
            let args = try String(contentsOf: cli.appendingPathExtension("args"), encoding: .utf8)
            #expect(args.hasPrefix(Policy.cliArguments.joined(separator: "\n") + "\n"))
            #expect(args.hasSuffix("\n-\n"))
            #expect(!args.contains(preview.focus))
            for feature in ["shell_tool", "shell_snapshot", "plugins", "apps", "hooks", "browser_use",
                            "computer_use", "image_generation", "view_image", "multi_agent"] {
                #expect(args.contains("--disable\n\(feature)\n"))
            }
            #expect(args.contains("--config\nweb_search=\"disabled\"\n"))
            #expect(args.contains("--config\nmcp_servers={}\n"))
        }
    }

    @Test(arguments: [
        "exit 0", Fixture.success + "\nexit 1",
        #"printf '%s' '{"title":"对比","points":[{"text":"仅有一篇","citations":[1]}]}' > "$dest""#,
        Fixture.success + "\n" + #"/bin/ln "$dest" "$0.copy""#,
        Fixture.success + "\n" + #"/bin/mv "$dest" "$0.copy" && /bin/ln -s "$0.copy" "$dest""#,
        #"/usr/bin/mkfifo "$dest""#,
        #"/usr/bin/head -c \#(Policy.maxReply + 1) /dev/zero > "$dest""#
    ])
    func rejectsMissingUntrustedPartialOrFailedOutput(_ command: String) async throws {
        try await withCLI(command) { preview, cli in
            await #expect(throws: Problem.self) {
                try await TopicEngine.run(preview, executable: cli, timeout: Fixture.timeout)
            }
            #expect(FileManager.default.fileExists(atPath: cli.appendingPathExtension("prompt").path))
        }
    }

    @Test func rejectsInvalidLaunchParametersBeforeExecution() async throws {
        try await withCLI(Fixture.success) { preview, cli in
            for timeout: TimeInterval in [0, -1, .infinity, .nan, Policy.aiTimeout + 1] {
                await #expect(throws: Problem.self) {
                    try await TopicEngine.run(preview, executable: cli, timeout: timeout)
                }
            }
            await #expect(throws: Problem.self) {
                try await TopicEngine.run(preview, executable: cli.deletingLastPathComponent(), timeout: Fixture.timeout)
            }
            #expect(!FileManager.default.fileExists(atPath: cli.appendingPathExtension("stage").path))
        }
    }

    @Test func allowsCLIThroughSymlinksOnlyToExecutableFiles() async throws {
        try await withCLI(Fixture.success) { preview, cli in
            let fm = FileManager.default
            let link = cli.appendingPathExtension("link")
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: cli.lastPathComponent)
            let report = try await TopicEngine.run(preview, executable: link, timeout: Fixture.timeout)
            #expect(report.title == "对比")
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cli.path)
            await #expect(throws: Problem.self) {
                try await TopicEngine.run(preview, executable: link, timeout: Fixture.timeout)
            }
            try fm.removeItem(at: cli)
            await #expect(throws: Problem.self) {
                try await TopicEngine.run(preview, executable: link, timeout: Fixture.timeout)
            }
        }
    }

    @Test func timeoutAndCancellationRemainDistinctEvenWhenTerminationIsIgnored() async throws {
        let command = "trap '' TERM\nexec /bin/sleep 12"
        try await withCLI(command) { preview, cli in
            await #expect(throws: Problem.self) {
                try await TopicEngine.run(preview, executable: cli, timeout: 0.2)
            }
        }
        try await withCLI(command) { preview, cli in
            let task = Task { try await TopicEngine.run(preview, executable: cli, timeout: Fixture.timeout) }
            try await Task.sleep(for: .milliseconds(150))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
    }
}
