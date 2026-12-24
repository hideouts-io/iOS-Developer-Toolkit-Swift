import Darwin
import Foundation
import Testing
import ToolkitCore
import ToolkitFeatures

/// Owns the host command's output consumer and a pre-opened, private one-byte stop control.
/// READY and EMITTED acknowledge producer execution, not delivery into an Instruments trace.
struct DVTFixtureTraffic: Sendable {
    private let control: FileHandle
    private let cancellation: CommandCancellation
    private let state: LockedValue<DVTFixtureTrafficState>
    private let completion: AsyncStream<Void>
    private let task: Task<Void, Never>
    private let observation: DVTFixtureObservation

    var isRunning: Bool {
        let value = state.current
        return !value.ended && value.failure == nil
    }
    var confirmedEmissions: Int { state.current.emissions }
    var standardErrorBytes: Int { state.current.standardErrorBytes }

    /// Adds only the owned control path; the supplied command's deadline and other fields remain.
    static func start(request: CommandRequest, control url: URL, runner: ProcessCommandRunner) async throws -> Self {
        try await start(request: request, control: url, runner: runner, observation: DVTFixtureObservation())
    }

    static func start(request: CommandRequest, control url: URL, runner: ProcessCommandRunner,
                      observation: DVTFixtureObservation) async throws -> Self {
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw DVTFixtureTrafficFailure.fileSystem(phase: "control_open", code: errno).toolkitError
        }
        let control = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else {
                throw DVTFixtureTrafficFailure.fileSystem(phase: "control_metadata", code: errno)
            }
            guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  metadata.st_mode & 0o777 == 0o600,
                  metadata.st_uid == getuid(), metadata.st_size == 1 else {
                throw DVTFixtureTrafficFailure.protocolViolation(event: "invalid_control_metadata")
            }
            var byte: UInt8 = 0
            guard pread(descriptor, &byte, 1, 0) == 1, byte == UInt8(ascii: "R") else {
                throw DVTFixtureTrafficFailure.protocolViolation(event: "invalid_initial_control")
            }
        } catch {
            let primary = DVTFixtureTrafficFailure.sanitized(error, phase: "control_validation")
            do { try control.close() }
            catch { throw primary.appendingDetail("fixture_control_close=failed") }
            throw primary
        }

        var updatedRequest = request
        updatedRequest.arguments.append(url.path)
        let command = updatedRequest
        let cancellation = CommandCancellation()
        let state = LockedValue(DVTFixtureTrafficState())
        let (readiness, ready) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (completion, completed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task<Void, Never> {
            do {
                observation.record(.commandEntered)
                let events = try runner.stream(command, cancellation: cancellation, timing: observation.commandTiming)
                observation.record(.commandCreated)
                for try await event in events {
                    do {
                        let announce = try state.withLock { try $0.consume(event) }
                        if announce { ready.yield(()); ready.finish() }
                    } catch {
                        let failure = DVTFixtureTrafficFailure.sanitized(error, phase: "protocol")
                        state.withLock { $0.record(failure, origin: .protocol) }
                        ready.finish(throwing: failure)
                        // Keep draining so the owner can request a natural, acknowledged exit.
                    }
                }
            } catch {
                state.withLock { $0.record(DVTFixtureTrafficFailure.sanitized(error, phase: "stream"), origin: .stream) }
            }
            let failure = state.withLock { value -> ToolkitError? in
                value.ended = true
                if value.failure == nil, !value.stopRequested || !value.naturalExitVerified {
                    value.record(DVTFixtureTrafficFailure.protocolViolation(event: "unexpected_producer_exit").toolkitError, origin: .unexpectedExit)
                }
                return value.failure
            }
            if let failure { ready.finish(throwing: failure) }
            else { ready.finish() }
            completed.yield(())
            completed.finish()
        }
        let traffic = Self(control: control, cancellation: cancellation, state: state, completion: completion, task: task, observation: observation)
        observation.record(.readyWaitEntered)
        do {
            try await withTimeout(60, operation: "DVT fixture readiness") {
                var iterator = readiness.makeAsyncIterator()
                guard try await iterator.next() != nil else {
                    throw DVTFixtureTrafficFailure.protocolViolation(event: "readiness_missing")
                }
            }
            observation.record(.readyWaitReturned)
            guard traffic.isRunning else {
                throw state.current.failure ?? DVTFixtureTrafficFailure.protocolViolation(event: "producer_already_ended").toolkitError
            }
            return traffic
        } catch {
            let failed = state.current
            let primary = failed.failure ?? DVTFixtureTrafficFailure.sanitized(error, phase: "readiness")
            observation.readinessFailed(DVTFixtureTrafficFailure.sanitized(error, phase: "readiness"))
            observation.publish(.startup, producer: failed.diagnosticSnapshot)
            do { try await traffic.stop() }
            catch {
                let cleanup = (error as? ToolkitError) ?? DVTFixtureTrafficFailure.sanitized(error, phase: "startup_cleanup")
                throw primary.appendingDetail("fixture_cleanup_kind=\(cleanup.kind.rawValue)\n\(cleanup.technicalDetail ?? "")")
            }
            throw primary
        }
    }

    /// Requests S through the retained descriptor and requires FINISHED plus normal exit zero.
    /// If that fails, parent cancellation is joined but descendant cleanup is explicitly unverified.
    /// A repeated call after completion returns the recorded outcome without touching the descriptor.
    func stop() async throws {
        let entry = state.withLock { value -> DVTFixtureStopEntry in
            if let result = value.stopResult { return .completed(result) }
            guard !value.stopRequested else { return .inProgress }
            value.stopRequested = true
            return .first
        }
        switch entry {
        case .completed(let result): return try result.get()
        case .inProgress:
            throw ToolkitError(.commandFailed, message: "The DVT fixture stop operation is already in progress.",
                               recovery: nil, technicalDetail: "fixture_phase=stop event=concurrent_stop")
        case .first: break
        }
        observation.record(.stopEntered)
        defer {
            observation.record(.finished)
            observation.publish(.stopped, producer: state.current.diagnosticSnapshot)
        }
        var primary: ToolkitError?
        var stopPhase = DVTFixtureObservation.StopPhase.controlWrite
        do {
            var byte = UInt8(ascii: "S")
            guard pwrite(control.fileDescriptor, &byte, 1, 0) == 1 else {
                throw DVTFixtureTrafficFailure.fileSystem(phase: "control_stop", code: errno)
            }
            observation.record(.controlWritten)
            stopPhase = .acknowledgement
            try await withTimeout(10, operation: "DVT fixture acknowledged exit") {
                var iterator = completion.makeAsyncIterator()
                guard await iterator.next() != nil else {
                    throw DVTFixtureTrafficFailure.protocolViolation(event: "exit_acknowledgement_missing")
                }
            }
            observation.record(.acknowledgementReturned)
            observation.record(.taskJoinEntered)
            await task.value
            observation.record(.taskJoined)
            stopPhase = .naturalExit
            let final = state.current
            guard final.naturalExitVerified else {
                throw final.failure ?? DVTFixtureTrafficFailure.protocolViolation(event: "natural_exit_unverified").toolkitError
            }
            stopPhase = .storedFailure
            if let failure = final.failure { throw failure }
        } catch {
            primary = state.current.failure ?? DVTFixtureTrafficFailure.sanitized(error, phase: "stop")
            observation.stopFailed(DVTFixtureTrafficFailure.sanitized(error, phase: "stop"), at: stopPhase)
            cancellation.cancel()
            observation.record(.taskJoinEntered)
            await task.value
            observation.record(.taskJoined)
        }
        do { try control.close(); observation.record(.controlClosed) }
        catch {
            observation.stopFailed(DVTFixtureTrafficFailure.sanitized(error, phase: "control_close"), at: .controlClose)
            let failure = DVTFixtureTrafficFailure.sanitized(error, phase: "control_close")
            if let original = primary { primary = original.appendingDetail("fixture_control_close_kind=\(failure.kind.rawValue)") }
            else { primary = failure }
        }
        if let primary {
            let cleanup = state.current.naturalExitVerified ? "verified" : "unverified"
            let failure = ToolkitError(.commandFailed, message: "The DVT fixture stop operation failed.",
                                       recovery: nil, technicalDetail: "fixture_stop_kind=\(primary.kind.rawValue)\nfixture_cleanup_gate=\(cleanup)\n\(primary.technicalDetail ?? "")")
            state.withLock { $0.stopResult = .failure(failure) }
            throw failure
        }
        state.withLock { $0.stopResult = .success(()) }
        print("[dvt diagnostic] phase=producer finished=true emitted=\(confirmedEmissions) stderr_bytes=\(standardErrorBytes)")
    }
}

private struct DVTFixtureTrafficState {
    var splitter: LineSplitter = {
        var value = LineSplitter()
        value.maximumLineLength = 256
        return value
    }()
    var ready = false
    var readinessAnnounced = false
    var emissions = 0
    var finished = false
    var standardOutputBytes = 0
    var standardErrorBytes = 0
    var stopRequested = false
    var ended = false
    var termination: CommandResult.Termination?
    var failure: ToolkitError?
    var failureOrigin: DVTFixtureObservation.FailureOrigin = .none
    var stopResult: Result<Void, ToolkitError>?

    var naturalExitVerified: Bool { finished && termination == .exited(0) }

    var diagnosticSnapshot: DVTFixtureObservation.ProducerState {
        let status: DVTFixtureObservation.StopResult
        switch stopResult {
        case .success?: status = .success
        case .failure?: status = .failure
        case nil: status = stopRequested ? .pending : .none
        }
        let observedTermination: DVTFixtureObservation.Termination
        switch termination {
        case .exited?: observedTermination = .exit
        case .signaled?: observedTermination = .signal
        case nil: observedTermination = .none
        }
        return DVTFixtureObservation.ProducerState(ready: ready, announced: readinessAnnounced, emitted: emissions,
            finished: finished, ended: ended, stdoutBytes: standardOutputBytes, stderrBytes: standardErrorBytes,
            termination: observedTermination, naturalExit: naturalExitVerified,
            failureKind: DVTFixtureObservation.Kind.classify(failure), failureOrigin: failureOrigin, stopResult: status)
    }

    mutating func record(_ error: ToolkitError, origin: DVTFixtureObservation.FailureOrigin) {
        if failure == nil { failure = error; failureOrigin = origin }
    }

    mutating func consume(_ event: CommandStreamEvent) throws -> Bool {
        switch event {
        case .standardOutput(let data):
            guard data.count <= 65_536 - standardOutputBytes else {
                throw DVTFixtureTrafficFailure.protocolViolation(event: "stdout_limit")
            }
            standardOutputBytes += data.count
            for line in splitter.consume(data) { try consumeLine(String(line)) }
            if ready, emissions > 0, !readinessAnnounced {
                readinessAnnounced = true
                return true
            }
        case .standardError(let data):
            guard data.count <= 1_048_576 - standardErrorBytes else {
                throw DVTFixtureTrafficFailure.protocolViolation(event: "stderr_limit")
            }
            standardErrorBytes += data.count
        case .finished(let result):
            termination = result.termination
            guard splitter.flush().isEmpty else {
                throw DVTFixtureTrafficFailure.protocolViolation(event: "unterminated_token")
            }
            guard result.succeeded else {
                let status: String
                switch result.termination {
                case .exited(let code): status = "exit_\(code)"
                case .signaled(let signal): status = "signal_\(signal)"
                }
                throw DVTFixtureTrafficFailure(toolkitError: ToolkitError(.commandFailed,
                    message: "The DVT fixture producer exited unsuccessfully.",
                    recovery: nil, technicalDetail: "fixture_phase=exit status=\(status)"))
            }
        }
        return false
    }

    private mutating func consumeLine(_ line: String) throws {
        guard line.utf8.count <= 256, !finished else {
            throw DVTFixtureTrafficFailure.protocolViolation(event: "invalid_line_length_or_order")
        }
        if line == DVTFixtureProgram.readyLine {
            guard !ready else { throw DVTFixtureTrafficFailure.protocolViolation(event: "duplicate_ready") }
            ready = true
            return
        }
        if line == DVTFixtureProgram.finishedLine {
            guard ready, emissions > 0, stopRequested else {
                throw DVTFixtureTrafficFailure.protocolViolation(event: "unsolicited_finish")
            }
            finished = true
            return
        }
        guard ready, line.hasPrefix(DVTFixtureProgram.emittedPrefix) else {
            throw DVTFixtureTrafficFailure.protocolViolation(event: "unexpected_token")
        }
        let count = line.dropFirst(DVTFixtureProgram.emittedPrefix.count)
        guard !count.isEmpty, count.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(count), (1...1_000_000).contains(value), value > emissions else {
            throw DVTFixtureTrafficFailure.protocolViolation(event: "invalid_emission_count")
        }
        emissions = value
    }
}

private enum DVTFixtureStopEntry {
    case first
    case inProgress
    case completed(Result<Void, ToolkitError>)
}

private struct DVTFixtureTrafficFailure: Error, Sendable {
    let toolkitError: ToolkitError

    static func protocolViolation(event: String) -> Self {
        Self(toolkitError: ToolkitError(.protocolViolation, message: "The DVT fixture producer did not complete its fixed protocol.",
                                       recovery: nil, technicalDetail: "fixture_phase=protocol event=\(event)"))
    }

    static func fileSystem(phase: String, code: Int32) -> Self {
        Self(toolkitError: ToolkitError(.fileSystem, message: "The DVT fixture control operation failed.",
                                       recovery: nil, technicalDetail: "fixture_phase=\(phase) errno=\(code)"))
    }

    static func sanitized(_ error: Error, phase: String) -> ToolkitError {
        if let error = error as? Self { return error.toolkitError }
        let kind = (error as? ToolkitError)?.kind ?? (error is CancellationError ? .cancelled : .internalInconsistency)
        return ToolkitError(kind, message: "The DVT fixture \(phase) operation failed.",
                            recovery: nil, technicalDetail: "fixture_phase=\(phase) thrown_kind=\(kind.rawValue)")
    }
}

@Suite("DVT fixture traffic (owned process integration)", .serialized)
struct DVTFixtureTrafficTests {
    @Test func sharedProducerAcknowledgesReadinessAndNaturalStop() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-traffic-process")
        defer { Self.removeOwnedDirectory(directory) }
        let runner = ProcessCommandRunner()
        let executable = try await Self.compileSharedProducer(in: directory, runner: runner)
        let control = directory.appendingPathComponent("control")
        try SecureFileIO.writeNewFile(Data("R".utf8), to: control, mode: 0o600)
        let request = CommandRequest(executable: executable, arguments: [], timeout: 30,
                                     displayName: "DVT fixture process", terminationGracePeriod: 3)
        let observation = DVTFixtureObservation()
        let traffic = try await DVTFixtureTraffic.start(request: request, control: control, runner: runner, observation: observation)
        #expect(traffic.isRunning)
        #expect(traffic.confirmedEmissions > 0)
        try await traffic.stop()
        #expect(!traffic.isRunning)
        let completed = observation.snapshot
        #expect(completed.producer?.naturalExit == true)
        #expect(completed.producer?.stopResult == .success)
        #expect(completed.joined && completed.closed)
        #expect(completed.command.contains { $0.phase == .processTerminated })
        #expect(try Data(contentsOf: control) == Data("S".utf8))

        // A repeated stop must not reopen the pathname or write through a recycled descriptor.
        try FileManager.default.removeItem(at: control)
        try SecureFileIO.writeNewFile(Data("Q".utf8), to: control, mode: 0o600)
        try await traffic.stop()
        #expect(try Data(contentsOf: control) == Data("Q".utf8))

        // The active producer and owner retain the original inode if its pathname is replaced.
        let replacedControl = directory.appendingPathComponent("replaced-control")
        try SecureFileIO.writeNewFile(Data("R".utf8), to: replacedControl, mode: 0o600)
        let replacedTraffic = try await DVTFixtureTraffic.start(request: request, control: replacedControl, runner: runner)
        do {
            try FileManager.default.removeItem(at: replacedControl)
            try SecureFileIO.writeNewFile(Data("Q".utf8), to: replacedControl, mode: 0o600)
        } catch {
            do { try await replacedTraffic.stop() }
            catch { Issue.record("The replaced-control fixture did not acknowledge cleanup.") }
            throw error
        }
        try await replacedTraffic.stop()
        #expect(!replacedTraffic.isRunning)
        #expect(try Data(contentsOf: replacedControl) == Data("Q".utf8))
        try await replacedTraffic.stop()
    }

    @Test func sharedProducerFailureCannotBecomeVerifiedCleanup() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-traffic-error")
        defer { Self.removeOwnedDirectory(directory) }
        let runner = ProcessCommandRunner()
        let executable = try await Self.compileSharedProducer(in: directory, runner: runner)
        let control = directory.appendingPathComponent("control")
        try SecureFileIO.writeNewFile(Data("R".utf8), to: control, mode: 0o600)
        let request = CommandRequest(executable: executable, arguments: [], timeout: 30,
                                     displayName: "DVT fixture failure process", terminationGracePeriod: 3)
        let traffic = try await DVTFixtureTraffic.start(request: request, control: control, runner: runner)
        do {
            let writer = try FileHandle(forUpdating: control)
            do {
                var byte = UInt8(ascii: "Q")
                try #require(pwrite(writer.fileDescriptor, &byte, 1, 0) == 1)
            } catch {
                do { try writer.close() }
                catch { Issue.record("The owned fixture test control descriptor did not close.") }
                throw error
            }
            try writer.close()
        } catch {
            do { try await traffic.stop() }
            catch { Issue.record("The owned fixture test did not acknowledge cleanup after a control error.") }
            throw error
        }
        do {
            try await withTimeout(5, operation: "DVT fixture failure exit") {
                while traffic.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            }
        } catch {
            do { try await traffic.stop() }
            catch { Issue.record("The owned fixture test did not acknowledge cleanup after its exit deadline.") }
            throw error
        }
        do {
            try await traffic.stop()
            Issue.record("The failed producer unexpectedly reported verified cleanup.")
        } catch let error as ToolkitError {
            #expect(error.kind == .commandFailed)
            #expect(error.technicalDetail?.contains("status=exit_67") == true)
            #expect(error.technicalDetail?.contains("fixture_cleanup_gate=unverified") == true)
            do {
                try await traffic.stop()
                Issue.record("The repeated stop unexpectedly lost the original failure.")
            } catch let repeated as ToolkitError {
                #expect(repeated == error)
            }
        }
    }

    @Test func exitBeforeReadinessFailsAndRedactsPrivatePaths() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-traffic-early-exit")
        defer { Self.removeOwnedDirectory(directory) }
        let control = directory.appendingPathComponent("control")
        try SecureFileIO.writeNewFile(Data("R".utf8), to: control, mode: 0o600)
        let request = CommandRequest(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [],
                                     timeout: 5, displayName: "DVT fixture early exit", terminationGracePeriod: 3)
        do {
            _ = try await DVTFixtureTraffic.start(request: request, control: control, runner: ProcessCommandRunner())
            Issue.record("A producer that exited before readiness unexpectedly started.")
        } catch let error as ToolkitError {
            #expect(error.kind == .protocolViolation)
            let redacted = !(error.message + (error.technicalDetail ?? "")).contains(directory.path)
            #expect(redacted)
        }
    }

    @Test func symbolicControlIsRefusedBeforeCommandLaunch() async throws {
        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-traffic-symlink")
        defer { Self.removeOwnedDirectory(directory) }
        let original = directory.appendingPathComponent("original")
        let control = directory.appendingPathComponent("control")
        let launched = directory.appendingPathComponent("launched")
        try SecureFileIO.writeNewFile(Data("R".utf8), to: original, mode: 0o600)
        try FileManager.default.createSymbolicLink(at: control, withDestinationURL: original)
        let request = CommandRequest(executable: URL(fileURLWithPath: "/usr/bin/touch"), arguments: [launched.path],
                                     timeout: 5, displayName: "DVT fixture refusal", terminationGracePeriod: 3)
        do {
            _ = try await DVTFixtureTraffic.start(request: request, control: control, runner: ProcessCommandRunner())
            Issue.record("A symbolic control file unexpectedly allowed launch.")
        } catch let error as ToolkitError {
            #expect(error.kind == .fileSystem)
        }
        #expect(!FileManager.default.fileExists(atPath: launched.path))
        #expect(try Data(contentsOf: original) == Data("R".utf8))
    }

    private static func compileSharedProducer(in directory: URL, runner: ProcessCommandRunner) async throws -> URL {
        let source = directory.appendingPathComponent("main.swift")
        let executable = directory.appendingPathComponent("producer")
        try SecureFileIO.writeNewFile(Data(DVTFixtureProgram.source.utf8), to: source, mode: 0o600)
        #if arch(arm64)
        let target = "arm64-apple-macos14.0"
        #else
        let target = "x86_64-apple-macos14.0"
        #endif
        let request = CommandRequest(executable: try AppleTool.xcrun.locate(),
                                     arguments: ["--sdk", "macosx", "swiftc", "-swift-version", "6", "-warnings-as-errors", "-target", target,
                                                 "-o", executable.path, source.path],
                                     timeout: 60, displayName: "Compile DVT fixture protocol", terminationGracePeriod: 3)
        let result = try await runner.run(request)
        try #require(result.succeeded, "The shared DVT fixture protocol did not compile.")
        return executable
    }

    private static func removeOwnedDirectory(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("The owned DVT fixture test directory did not close cleanly.") }
    }
}
