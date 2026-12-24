import Foundation
import Testing
import ToolkitCore

@Suite("DVT failed startup (owned process integration)", .serialized)
struct DVTFixtureFailureTests {
    @Test func readinessDeadlineRetainsPrimaryAndJoinsSilentProducer() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-ready-deadline")
        defer { Self.removeOwnedDirectory(directory) }
        let executable = try await Self.compileSilentProducer(in: directory)
        let control = directory.appendingPathComponent("control")
        try SecureFileIO.writeNewFile(Data("R".utf8), to: control, mode: 0o600)
        let observation = DVTFixtureObservation()
        let request = CommandRequest(executable: executable, arguments: [], timeout: 120,
                                     displayName: "DVT silent readiness proof", terminationGracePeriod: 3)
        do {
            let traffic = try await DVTFixtureTraffic.start(request: request, control: control,
                                                          runner: ProcessCommandRunner(), observation: observation)
            try await traffic.stop()
            Issue.record("A silent producer unexpectedly acknowledged readiness.")
        } catch let error as ToolkitError {
            #expect(error.kind == .timedOut)
        }
        let observed = observation.snapshot
        #expect(observed.caught == .timedOut)
        #expect(observed.startup?.failureKind == DVTFixtureObservation.Kind.none)
        #expect(observed.startup?.failureOrigin == DVTFixtureObservation.FailureOrigin.none)
        #expect(observed.producer?.ended == true)
        #expect(observed.producer?.naturalExit == false)
        #expect(observed.producer?.stopResult == .failure)
        #expect(observed.joined && observed.closed)
        #expect(observed.command.contains { $0.phase == .processTerminated })
        #expect(observed.command.contains { $0.phase == .stdoutClosed })
        #expect(observed.command.contains { $0.phase == .stderrClosed })
        #expect(!observed.command.contains { $0.phase == .deadlineFired })
        #expect(try Data(contentsOf: control) == Data("S".utf8))
    }

    @Test func commandDeadlineRetainsStreamOriginAndActualExit() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-stream-deadline")
        defer { Self.removeOwnedDirectory(directory) }
        let executable = try await Self.compileSilentProducer(in: directory)
        let control = directory.appendingPathComponent("control")
        try SecureFileIO.writeNewFile(Data("R".utf8), to: control, mode: 0o600)
        let observation = DVTFixtureObservation()
        let request = CommandRequest(executable: executable, arguments: [], timeout: 2,
                                     displayName: "DVT owned stream deadline proof", terminationGracePeriod: 3)
        do {
            let traffic = try await DVTFixtureTraffic.start(request: request, control: control,
                                                          runner: ProcessCommandRunner(), observation: observation)
            try await traffic.stop()
            Issue.record("A silent timed producer unexpectedly acknowledged readiness.")
        } catch let error as ToolkitError {
            #expect(error.kind == .timedOut)
        }
        let observed = observation.snapshot
        #expect(observed.startup?.failureKind == .timedOut)
        #expect(observed.startup?.failureOrigin == .stream)
        #expect(observed.producer?.ended == true)
        #expect(observed.producer?.naturalExit == false)
        #expect(observed.joined && observed.closed)
        #expect(observed.command.contains { $0.phase == .deadlineFired })
        #expect(observed.command.contains { $0.phase == .processTerminated })
        #expect(observed.command.contains { $0.phase == .resultPublished })
    }

    /// A real native child observes the stop byte but never sends the readiness protocol.
    private static func compileSilentProducer(in directory: URL) async throws -> URL {
        let source = directory.appendingPathComponent("silent.swift")
        let executable = directory.appendingPathComponent("silent-producer")
        let program = """
        import Darwin
        import Foundation
        guard CommandLine.arguments.count == 2 else { exit(64) }
        let control = open(CommandLine.arguments[1], O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard control >= 0 else { exit(65) }
        while true {
            var byte: UInt8 = 0
            guard pread(control, &byte, 1, 0) == 1 else { exit(66) }
            if byte == 83 { guard close(control) == 0 else { exit(70) }; exit(0) }
            guard byte == 82 else { exit(67) }
            Thread.sleep(forTimeInterval: 0.01)
        }
        """
        try SecureFileIO.writeNewFile(Data(program.utf8), to: source, mode: 0o600)
        let request = CommandRequest(executable: try AppleTool.xcrun.locate(),
            arguments: ["--sdk", "macosx", "swiftc", "-swift-version", "6", "-warnings-as-errors", "-o", executable.path, source.path],
            timeout: 60, displayName: "Compile silent DVT proof", terminationGracePeriod: 3)
        let result = try await ProcessCommandRunner().run(request)
        try #require(result.succeeded, "The owned silent producer did not compile.")
        return executable
    }

    private static func removeOwnedDirectory(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("The owned failed-start proof directory did not close cleanly.") }
    }
}
