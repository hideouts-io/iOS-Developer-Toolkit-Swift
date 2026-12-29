import Darwin
import DeviceKit
import Foundation
import Testing
@testable import ToolkitFeatures
import ToolkitCore

@Suite("GPX source ownership", .serialized)
struct GPXOwnershipTests {
    private func playback(runner: NativeGPXRunner, count: Int) throws -> GPXPlayback {
        let target = DeviceTarget(kind: .simulator, udid: NativeGPXRunner.targetID, name: "Owned GPX fixture", osVersion: "26.6", usbmuxDeviceID: nil, coreDeviceIdentifier: nil, transport: .local)
        let points = (0..<count).map { index in
            GPXPoint(coordinates: Coordinates(latitude: Double(index + 1), longitude: 2), time: nil)
        }
        let controller = LocationController(coreDevice: CoreDeviceClient(runner: runner), simulators: SimulatorClient(runner: runner), usbmux: USBMuxClient())
        return try GPXPlayback(points: points, timing: .fixedInterval(seconds: 0.5), target: target, controller: controller)
    }

    @Test func cancellationDuringFinalWriteDoesNotFinish() async throws {
        try await withNativeGPXRunner(failingRequest: nil) { runner in
            let playback = try playback(runner: runner, count: 1)
            let progress = LockedValue<[Int]>([])
            let task = Task { try await playback.run { index, _ in progress.withLock { $0.append(index) } } }
            try await runner.waitForWrite()
            task.cancel()
            try await runner.releaseWrite()
            let result = await task.result
            switch result {
            case .success: Issue.record("Cancellation during the final write must remain cancellation.")
            case .failure(let error): #expect(OperationOutcome.from(error) == .cancelled)
            }
            #expect(await playback.state == .stopped)
            #expect(progress.current == [1])
            #expect(await runner.requestsSnapshot().count == 1)
        }
    }

    @Test func concurrentRunCannotOwnAnotherWrite() async throws {
        try await withNativeGPXRunner(failingRequest: nil) { runner in
            let playback = try playback(runner: runner, count: 1)
            let first = Task { try await playback.run { _, _ in } }
            try await runner.waitForWrite()
            do {
                try await playback.run { _, _ in }
                Issue.record("Concurrent playback must be rejected before another command starts.")
            } catch let error as ToolkitError {
                #expect(error.kind == .invalidInput)
            }
            try await runner.releaseWrite()
            try await first.value
            #expect(await runner.requestsSnapshot().count == 1)
            #expect(await playback.state == .finished)
        }
    }

    @Test func completedPlaybackCannotRunAgain() async throws {
        try await withNativeGPXRunner(failingRequest: nil) { runner in
            let playback = try playback(runner: runner, count: 1)
            let first = Task { try await playback.run { _, _ in } }
            try await runner.waitForWrite()
            try await runner.releaseWrite()
            try await first.value
            do {
                try await playback.run { _, _ in }
                Issue.record("A completed source cannot be reused for another playback.")
            } catch let error as ToolkitError {
                #expect(error.kind == .invalidInput)
            }
            #expect(await runner.requestsSnapshot().count == 1)
        }
    }

    @Test func failedLaterWriteDoesNotReportCompletion() async throws {
        try await withNativeGPXRunner(failingRequest: 2) { runner in
            let playback = try playback(runner: runner, count: 2)
            let progress = LockedValue<[Int]>([])
            let task = Task { try await playback.run { index, _ in progress.withLock { $0.append(index) } } }
            try await runner.waitForWrite()
            try await runner.releaseWrite()
            let result = await task.result
            switch result {
            case .success: Issue.record("A failed point must fail playback.")
            case .failure(let error): #expect(OperationOutcome.from(error) == .failed)
            }
            if case .failed = await playback.state {} else { Issue.record("The failed source must retain a failed state.") }
            #expect(progress.current == [1])
            #expect(await runner.requestsSnapshot().count == 2)
        }
    }

    @Test func twoAcknowledgedWritesFinishNormally() async throws {
        try await withNativeGPXRunner(failingRequest: nil) { runner in
            let playback = try playback(runner: runner, count: 2)
            let progress = LockedValue<[Int]>([])
            let task = Task { try await playback.run { index, _ in progress.withLock { $0.append(index) } } }
            try await runner.waitForWrite()
            try await runner.releaseWrite()
            try await task.value
            #expect(progress.current == [1, 2])
            #expect(await playback.state == .finished)
            #expect(await runner.requestsSnapshot().count == 2)
        }
    }

    @Test func cancellationAwaitsSuccessfulWriteAcknowledgement() async throws {
        try await withNativeGPXRunner(failingRequest: nil) { runner in
            let playback = try playback(runner: runner, count: 1)
            let acknowledgement = GPXWriteAcknowledgement()
            let completed = LockedValue(false)
            let task = Task {
                defer { completed.withLock { $0 = true } }
                try await playback.runReportingWrites { _, _ in await acknowledgement.hold() }
            }
            try await runner.waitForWrite()
            try await runner.releaseWrite()
            do {
                try await acknowledgement.waitUntilHeld()
                task.cancel()
                #expect(await playback.state == .playing(index: 1, total: 1))
                #expect(!completed.current)
            } catch {
                await acknowledgement.release()
                _ = await task.result
                throw error
            }
            await acknowledgement.release()
            switch await task.result {
            case .success: Issue.record("Cancellation must remain visible after the successful write report settles.")
            case .failure(let error): #expect(OperationOutcome.from(error) == .cancelled)
            }
            #expect(completed.current)
            #expect(await playback.state == .stopped)
            #expect(await runner.requestsSnapshot().count == 1)
        }
    }
}

/// Acknowledges the actual completed fixture write only when its owner releases the report.
private actor GPXWriteAcknowledgement {
    private var held = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            held = true
        }
    }

    func waitUntilHeld() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !held {
            guard ContinuousClock.now < deadline else {
                throw ToolkitError.timedOut("GPX successful write report", after: 5)
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private func withNativeGPXRunner(failingRequest: Int?, body: @Sendable (NativeGPXRunner) async throws -> Void) async throws {
    let runner = try NativeGPXRunner(failingRequest: failingRequest)
    do {
        try await body(runner)
    } catch {
        do { try await runner.cleanup() } catch { Issue.record("Owned GPX fixture cleanup failed: \(error)") }
        throw error
    }
    try await runner.cleanup()
}

/// Exercises actual child exit and pipe drainage at the command boundary, without invoking
/// simctl. The detached first command deliberately settles after caller cancellation.
private actor NativeGPXRunner: CommandRunning {
    static let targetID = "GPX-OWNED-FIXTURE"
    private let directory: URL
    private let fifo: URL
    private let failingRequest: Int?
    private var writer: Int32?
    private var requests: [CommandRequest] = []
    private var ready: Result<Void, ToolkitError>?
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var children: [Task<CommandResult, Error>] = []

    init(failingRequest: Int?) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("idt-gpx-owned-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let fifo = directory.appendingPathComponent("write-control")
        guard mkfifo(fifo.path, 0o600) == 0 else {
            let code = errno
            try FileManager.default.removeItem(at: directory)
            throw ToolkitError(.fileSystem, message: "Could not create the owned GPX pipe.", recovery: nil, technicalDetail: "errno=\(code)")
        }
        let descriptor = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            try FileManager.default.removeItem(at: directory)
            throw ToolkitError(.fileSystem, message: "Could not open the owned GPX pipe.", recovery: nil, technicalDetail: "errno=\(code)")
        }
        var byte: UInt8 = 82
        guard write(descriptor, &byte, 1) == 1 else {
            let code = errno
            let closeResult = close(descriptor)
            try FileManager.default.removeItem(at: directory)
            throw ToolkitError(.fileSystem, message: "Could not seed the owned GPX pipe.", recovery: nil, technicalDetail: "errno=\(code), close=\(closeResult)")
        }
        self.directory = directory
        self.fifo = fifo
        self.writer = descriptor
        self.failingRequest = failingRequest
    }

    func requestsSnapshot() -> [CommandRequest] { requests }

    func waitForWrite() async throws {
        if let ready { return try ready.get() }
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func releaseWrite() throws {
        guard let descriptor = writer else { return }
        writer = nil
        guard close(descriptor) == 0 else {
            throw ToolkitError(.fileSystem, message: "Could not close the owned GPX pipe.", recovery: nil, technicalDetail: "errno=\(errno)")
        }
    }

    func cleanup() async throws {
        try releaseWrite()
        for child in children { _ = try await child.value }
        try FileManager.default.removeItem(at: directory)
    }

    private func reportReady(_ result: Result<Void, ToolkitError>) {
        guard ready == nil else { return }
        ready = result
        for waiter in waiters { waiter.resume(with: result.mapError { $0 as Error }) }
        waiters = []
    }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        guard request.executable.path == "/usr/bin/xcrun", request.arguments.count == 5,
              request.arguments[0] == "simctl", request.arguments[1] == "location",
              request.arguments[2] == Self.targetID, request.arguments[3] == "set" else {
            throw ToolkitError(.invalidInput, message: "The GPX fixture accepts only its captured location writes.", recovery: nil, technicalDetail: nil)
        }
        requests.append(request)
        let index = requests.count
        let native = CommandRequest(executable: URL(fileURLWithPath: index == 1 ? "/bin/cat" : failingRequest == index ? "/usr/bin/false" : "/usr/bin/true"), arguments: index == 1 ? [fifo.path] : [], environment: CommandEnvironment.minimal(adding: [:]), workingDirectory: directory, standardInput: nil, timeout: 5, outputLimit: 1024, displayName: "Owned GPX command boundary", terminationGracePeriod: 1)
        let child = Task.detached { [self] in
            do {
                var final: CommandResult?
                for try await event in ProcessCommandRunner().stream(native) {
                    if case .standardOutput(let bytes) = event, index == 1, bytes.contains(82) {
                        await reportReady(.success(()))
                    }
                    if case .finished(let result) = event { final = result }
                }
                guard let final else {
                    throw ToolkitError(.internalInconsistency, message: "Owned GPX command ended without an exit result.", recovery: nil, technicalDetail: nil)
                }
                if index == 1, !final.standardOutput.contains(82) {
                    throw ToolkitError(.internalInconsistency, message: "Owned GPX command never acknowledged its pipe.", recovery: nil, technicalDetail: nil)
                }
                return CommandResult(request: request, termination: final.termination, standardOutput: final.standardOutput, standardError: final.standardError, standardOutputTruncated: final.standardOutputTruncated, standardErrorTruncated: final.standardErrorTruncated, startedAt: final.startedAt, finishedAt: final.finishedAt)
            } catch {
                if index == 1 { await reportReady(.failure(ToolkitError.wrap(error, message: "Owned GPX command did not reach its write boundary.", recovery: nil))) }
                throw error
            }
        }
        children.append(child)
        return try await child.value
    }

    nonisolated func stream(_ request: CommandRequest) -> AsyncThrowingStream<CommandStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: ToolkitError(.unsupported, message: "The GPX fixture supports completed location commands only.", recovery: nil, technicalDetail: nil))
        }
    }
}
