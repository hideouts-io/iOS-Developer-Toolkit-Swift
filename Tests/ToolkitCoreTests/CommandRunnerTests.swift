import Darwin
import Foundation
import Testing
@testable import ToolkitCore

@Suite("CommandRunner")
struct CommandRunnerTests {
    let runner = ProcessCommandRunner()

    func shell(_ script: String, timeout: TimeInterval? = 10, input: Data? = nil, limit: Int = 1 << 20) -> CommandRequest {
        CommandRequest(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            standardInput: input,
            timeout: timeout,
            outputLimit: limit,
            displayName: "test shell",
            terminationGracePeriod: 1
        )
    }

    /// Display names are logged publicly, so identifiers, paths, and values must never appear.
    @Test func defaultDisplayNamesContainNoIdentifiers() throws {
        #expect(CommandRequest.defaultDisplayName(tool: "simctl", arguments: ["boot", "780C6431-EBAF-4AAE-AA6C-E8886DD4D415"]) == "simctl boot")
        #expect(CommandRequest.defaultDisplayName(tool: "devicectl", arguments: ["device", "info", "details", "--device", "00008110-001234560ABC801E"]) == "devicectl device info details")
        #expect(CommandRequest.defaultDisplayName(tool: "simctl", arguments: ["openurl", "booted", "https://example.com"]) == "simctl openurl booted")
        #expect(CommandRequest.defaultDisplayName(tool: "open", arguments: ["/Users/someone/Case.trace"]) == "open")
        #expect(CommandRequest.defaultDisplayName(tool: "devicectl", arguments: ["list", "devices", "--json-output", "/tmp/x.json"]) == "devicectl list devices")
        let request = try XcodeTool.simctl.request(["shutdown", "780C6431-EBAF-4AAE-AA6C-E8886DD4D415"])
        #expect(request.displayName == "simctl shutdown")
    }

    @Test func capturesStandardOutputAndError() async throws {
        let result = try await runner.run(shell("printf out; printf err 1>&2"))
        #expect(result.succeeded)
        #expect(result.standardOutputText == "out")
        #expect(result.standardErrorText == "err")
        #expect(result.exitCode == 0)
    }

    @Test func returnsNonZeroExitWithoutThrowing() async throws {
        let result = try await runner.run(shell("echo nope 1>&2; exit 7"))
        #expect(!result.succeeded)
        #expect(result.exitCode == 7)
        #expect(result.technicalSummary.contains("Exit status: 7"))
        #expect(result.technicalSummary.contains("nope"))
    }

    @Test func argumentsAreNotInterpretedByAShell() async throws {
        let request = CommandRequest(
            executable: URL(fileURLWithPath: "/bin/echo"),
            arguments: ["$(whoami)", "; rm -rf /", "`id`"],
            timeout: 10
        )
        let result = try await runner.run(request)
        #expect(result.standardOutputText == "$(whoami) ; rm -rf / `id`\n")
    }

    @Test func passesStandardInput() async throws {
        let result = try await runner.run(shell("cat", input: Data("secret-password\n".utf8)))
        #expect(result.standardOutputText == "secret-password\n")
    }

    @Test func timeoutThrowsTimedOut() async throws {
        let start = Date()
        await #expect(throws: ToolkitError.self) {
            _ = try await runner.run(shell("sleep 30", timeout: 0.5))
        }
        #expect(Date().timeIntervalSince(start) < 10)
        do {
            _ = try await runner.run(shell("sleep 30", timeout: 0.3))
            Issue.record("expected timeout")
        } catch let error as ToolkitError {
            #expect(error.kind == .timedOut)
        }
    }

    @Test func cancellationStopsTheProcess() async throws {
        let task = Task {
            try await runner.run(shell("sleep 30", timeout: nil))
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let start = Date()
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch let error as ToolkitError {
            #expect(error.kind == .cancelled)
        }
        #expect(Date().timeIntervalSince(start) < 8)
    }

    // Acknowledge reset signal handling before any fallible parent setup can cancel the child.
    private static let ownedCancellationScript = """
        child=
        trap '
            result=$?
            trap - EXIT TERM
            if [ -n "$child" ]; then
                if kill -TERM "$child"; then
                    wait "$child"; child_status=$?
                    child=
                    if [ "$child_status" -ne 143 ]; then
                        printf "owned child wait failed\\n" >&2
                        [ "$result" -ne 0 ] || result=6
                    fi
                else
                    wait "$child"; child_status=$?
                    child=
                    printf "owned child termination failed\\n" >&2
                    [ "$result" -ne 0 ] || result=7
                fi
            fi
            exit "$result"
        ' EXIT
        trap 'printf "cancel received\\n"; IFS= read -r release < "$1" || exit 2; printf "after release\\n"; exit 0' TERM
        (
            trap - EXIT TERM
            printf 'armed\\n' > "$3" || exit 4
            exec /bin/sleep 30
        ) & child=$!
        IFS= read -r child_ready < "$3" || exit 4
        [ "$child_ready" = armed ] || exit 4
        printf '%s\\n' "$child" > "$2" || exit 5
        printf 'ready:%s\\n' "$$"
        wait "$child"
        child=
        exit 1
        """

    @Test(.timeLimit(.minutes(1))) func ownedCancellationWaitsForChildExitAndDrainsOutput() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "owned-command")
        defer { try? FileManager.default.removeItem(at: directory) }
        let barrier = directory.appendingPathComponent("exit-barrier")
        let childPIDFile = directory.appendingPathComponent("child-pid")
        let childReady = directory.appendingPathComponent("child-ready")
        try #require(mkfifo(barrier.path, 0o600) == 0)
        try #require(mkfifo(childReady.path, 0o600) == 0)
        let descriptor = open(barrier.path, O_RDWR | O_NONBLOCK)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        // The child acknowledges SIGTERM but waits for a test-controlled release before exit.
        // A FIFO makes each assertion depend on a real process state rather than a delay.
        let request = CommandRequest(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", Self.ownedCancellationScript, "owned-command", barrier.path, childPIDFile.path, childReady.path],
                                     timeout: 10, displayName: "owned cancellation test", terminationGracePeriod: 3)
        let cancellation = CommandCancellation()
        let (lines, delivered) = AsyncStream<String>.makeStream()
        let ended = LockedValue(false)
        let fixtureErrors = LockedValue(Data())
        let task = Task<Void, Error> {
            defer { ended.withLock { $0 = true }; delivered.finish() }
            var buffered = ""
            for try await event in runner.stream(request, cancellation: cancellation) {
                if case .standardOutput(let data) = event {
                    buffered.append(String(decoding: data, as: UTF8.self))
                    while let newline = buffered.firstIndex(of: "\n") {
                        delivered.yield(String(buffered[..<newline]))
                        buffered.removeSubrange(...newline)
                    }
                } else if case .standardError(let data) = event {
                    fixtureErrors.withLock { $0.append(data) }
                }
            }
        }
        defer {
            cancellation.cancel()
            let release = Data("release\n".utf8)
            _ = release.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        }
        var iterator = lines.makeAsyncIterator()
        let ready = try #require(await iterator.next())
        let pid = try #require(Int32(ready.replacingOccurrences(of: "ready:", with: "")))
        let childPID = try #require(Int32(String(contentsOf: childPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(ready.hasPrefix("ready:") && pid > 0)
        #expect(childPID > 0 && kill(childPID, 0) == 0)
        cancellation.cancel()
        #expect(await iterator.next() == "cancel received")
        #expect(!ended.current)
        #expect(kill(pid, 0) == 0)
        let release = Data("release\n".utf8)
        let written = release.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        #expect(written == release.count)
        #expect(await iterator.next() == "after release")
        do {
            try await task.value
            Issue.record("Expected cancellation after the child exited")
        } catch let error as ToolkitError {
            #expect(error.kind == .cancelled)
        }
        #expect(ended.current)
        let fixtureErrorText = String(decoding: fixtureErrors.current, as: UTF8.self)
        let ownedJob = #"( trap - EXIT TERM; printf 'armed\n' > "$3" || exit 4; exec /bin/sleep 30 )"#
        let expectedTerminationNotice = #"\Aowned-command: line [0-9]+: +\#(childPID) Terminated: 15 +"#
            + NSRegularExpression.escapedPattern(for: ownedJob) + #"\n\z"#
        let fixtureCleanupSucceeded = fixtureErrorText.isEmpty
            || fixtureErrorText.range(of: expectedTerminationNotice, options: .regularExpression) != nil
        #expect(fixtureCleanupSucceeded)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(kill(childPID, 0) == -1 && errno == ESRCH)
    }

    @Test func ownedCancellationFixturePreservesSetupFailure() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "owned-command-setup")
        defer { try? FileManager.default.removeItem(at: directory) }
        let barrier = directory.appendingPathComponent("exit-barrier")
        try Data("release\n".utf8).write(to: barrier)
        let childReady = directory.appendingPathComponent("child-ready")
        try #require(mkfifo(childReady.path, 0o600) == 0)
        let invalidPIDOutput = directory.appendingPathComponent("pid-output-directory")
        try FileManager.default.createDirectory(at: invalidPIDOutput, withIntermediateDirectories: false)
        let request = CommandRequest(executable: URL(fileURLWithPath: "/bin/sh"),
                                     arguments: ["-c", Self.ownedCancellationScript, "owned-command", barrier.path, invalidPIDOutput.path, childReady.path],
                                     timeout: 10, displayName: "owned setup failure test", terminationGracePeriod: 3)
        let result = try await runner.run(request)
        #expect(result.exitCode == 5)
        #expect(result.standardOutput.isEmpty)
        #expect(result.standardErrorText.contains("Is a directory"))
        #expect(!result.standardErrorText.contains("owned child wait failed"))
        #expect(!result.standardErrorText.contains("owned child termination failed"))
    }

    @Test func anOwnedCommandCancelledBeforeLaunchNeverStarts() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "cancelled-command")
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("launched")
        let request = CommandRequest(executable: URL(fileURLWithPath: "/usr/bin/touch"), arguments: [marker.path], timeout: 10)
        let cancellation = CommandCancellation()
        cancellation.cancel()
        do {
            for try await _ in runner.stream(request, cancellation: cancellation) {}
            Issue.record("Expected refusal of a command cancelled before launch")
        } catch let error as ToolkitError {
            #expect(error.kind == .cancelled)
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func missingExecutableIsActionable() async throws {
        let request = CommandRequest(executable: URL(fileURLWithPath: "/nonexistent/tool"), arguments: [])
        do {
            _ = try await runner.run(request)
            Issue.record("expected failure")
        } catch let error as ToolkitError {
            #expect(error.kind == .toolMissing)
            #expect(error.recovery != nil)
        }
    }

    @Test func relativeExecutableIsRejected() async throws {
        do {
            _ = try await runner.run(CommandRequest(executable: URL(fileURLWithPath: "tool", relativeTo: nil), arguments: []))
        } catch let error as ToolkitError {
            #expect(error.kind == .toolMissing || error.kind == .permissionDenied)
        }
    }

    @Test func outputLimitTruncatesBufferButStreamsEverything() async throws {
        var streamed = 0
        var final: CommandResult?
        for try await event in runner.stream(shell("head -c 200000 /dev/zero", limit: 1000)) {
            switch event {
            case .standardOutput(let data): streamed += data.count
            case .standardError: break
            case .finished(let result): final = result
            }
        }
        #expect(streamed == 200_000)
        #expect(final?.standardOutput.count == 1000)
        #expect(final?.standardOutputTruncated == true)
    }

    @Test func minimalEnvironmentDropsInheritedSecrets() async throws {
        setenv("TOOLKIT_TEST_SECRET", "leak", 1)
        defer { unsetenv("TOOLKIT_TEST_SECRET") }
        let result = try await runner.run(shell("echo \"[$TOOLKIT_TEST_SECRET]\"; echo $PATH"))
        #expect(result.standardOutputText.hasPrefix("[]\n"))
        #expect(result.standardOutputText.contains("/usr/bin:/bin:/usr/sbin:/sbin"))
    }

    @Test func worldWritableExecutableIsRefused() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "runner-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("tool")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: tool)
        chmod(tool.path, 0o777)
        do {
            _ = try await runner.run(CommandRequest(executable: tool, arguments: []))
            Issue.record("expected refusal")
        } catch let error as ToolkitError {
            #expect(error.kind == .permissionDenied)
        }
    }

    @Test func displayQuotingIsSafe() {
        #expect(ShellQuoting.quote("simple") == "simple")
        #expect(ShellQuoting.quote("has space") == "'has space'")
        #expect(ShellQuoting.quote("it's") == "'it'\"'\"'s'")
        #expect(ShellQuoting.quote("") == "''")
    }
}
