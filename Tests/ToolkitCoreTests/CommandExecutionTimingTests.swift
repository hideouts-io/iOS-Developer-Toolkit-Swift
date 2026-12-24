import Dispatch
import Foundation
import Testing
@testable import ToolkitCore

@Suite("Command execution timing")
struct CommandExecutionTimingTests {
    @Test func observesRealOutputWithoutRetainingRequestData() async throws {
        let timing = CommandExecutionTiming()
        let marker = "private-command-value-\(UUID().uuidString)"
        let request = CommandRequest(executable: URL(fileURLWithPath: "/bin/echo"), arguments: [marker], timeout: 5)
        let result = try await ProcessCommandRunner().run(request, timing: timing)
        #expect(result.standardOutputText == marker + "\n")
        #expect(result.succeeded)
        let samples = timing.samples
        try expectOrdered([.runnerEntered, .executionAllocated, .validationStarted, .validationCompleted,
                           .processConfigured, .launchStarted, .launchReturned, .deadlineScheduled], in: samples)
        try expectOrdered([.processTerminated, .resultReady, .resultPublished], in: samples)
        #expect(samples.contains { $0.phase == .stdoutClosed })
        #expect(samples.contains { $0.phase == .stderrClosed })
        #expect(!samples.contains { $0.phase == .deadlineCallbackEntered || $0.phase == .deadlineLockAcquired || $0.phase == .deadlineFired })
        #expect(!String(describing: samples).contains(marker))
        expectBoundedMonotonic(samples)
    }

    @Test(.timeLimit(.minutes(1))) func observesActualTimeoutWithoutChangingItsError() async throws {
        let timing = CommandExecutionTiming()
        let request = CommandRequest(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                                     timeout: 0.2, terminationGracePeriod: 1)
        do {
            _ = try await ProcessCommandRunner().run(request, timing: timing)
            Issue.record("Expected command timeout")
        } catch let error as ToolkitError {
            #expect(error.kind == .timedOut)
        }
        let samples = timing.samples
        try expectOrdered([.deadlineScheduled, .deadlineCallbackEntered, .deadlineLockAcquired, .deadlineFired,
                           .terminationRequested, .processTerminated,
                           .resultReady, .resultPublished], in: samples)
        // Exit/output callbacks can publish while the timeout callback is still returning
        // from terminate(). The runner deliberately does not join that callback.
        if samples.contains(where: { $0.phase == .terminationSignalReturned }) {
            try expectOrdered([.terminationRequested, .terminationSignalReturned], in: samples)
        }
        let launched = try #require(samples.first { $0.phase == .launchReturned })
        let entered = try #require(samples.first { $0.phase == .deadlineCallbackEntered })
        #expect(entered.elapsedNanoseconds - launched.elapsedNanoseconds >= 190_000_000)
        #expect(timing.elapsedNanoseconds < 10_000_000_000)
        expectBoundedMonotonic(samples)
    }

    @Test func observesOwnedStreamOutputAndNormalExit() async throws {
        let timing = CommandExecutionTiming()
        let cancellation = CommandCancellation()
        let marker = "private-owned-value-\(UUID().uuidString)"
        let request = CommandRequest(executable: URL(fileURLWithPath: "/bin/echo"), arguments: [marker], timeout: 5)
        var output = Data()
        var final: CommandResult?
        let events = try ProcessCommandRunner().stream(request, cancellation: cancellation, timing: timing)
        for try await event in events {
            switch event {
            case .standardOutput(let data): output.append(data)
            case .standardError: Issue.record("The owned echo command produced unexpected standard error.")
            case .finished(let result): final = result
            }
        }
        let result = try #require(final)
        #expect(result.succeeded)
        #expect(output == Data((marker + "\n").utf8))
        #expect(result.standardOutput == output)
        let samples = timing.samples
        try expectOrdered([.runnerEntered, .executionAllocated, .validationStarted, .validationCompleted,
                           .processConfigured, .launchStarted, .launchReturned, .deadlineScheduled], in: samples)
        try expectOrdered([.processTerminated, .resultReady, .resultPublished], in: samples)
        try expectOrdered([.stdoutClosed, .resultReady], in: samples)
        try expectOrdered([.stderrClosed, .resultReady], in: samples)
        #expect(!samples.contains { $0.phase == .cancellationRequested || $0.phase == .deadlineFired })
        #expect(!String(describing: samples).contains(marker))
        do {
            _ = try ProcessCommandRunner().stream(request, cancellation: CommandCancellation(), timing: timing)
            Issue.record("Expected reused owned-stream observation rejection")
        } catch let error as ToolkitError {
            #expect(error.kind == .internalInconsistency)
        }
        #expect(timing.samples == samples)
        expectBoundedMonotonic(samples)
    }

    @Test(.timeLimit(.minutes(1))) func observesOwnedCancellationOnlyAfterExitAndOutputDrain() async throws {
        let timing = CommandExecutionTiming()
        let cancellation = CommandCancellation()
        let request = CommandRequest(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                                     timeout: 5, terminationGracePeriod: 1)
        let events = try ProcessCommandRunner().stream(request, cancellation: cancellation, timing: timing)
        // Stream construction returns after synchronous launch. Keep consuming after cancellation.
        cancellation.cancel()
        do {
            for try await _ in events {}
            Issue.record("Expected owned-command cancellation")
        } catch let error as ToolkitError {
            #expect(error.kind == .cancelled)
        }
        let samples = timing.samples
        try expectOrdered([.launchReturned, .deadlineScheduled, .cancellationRequested, .terminationRequested,
                           .processTerminated, .resultReady, .resultPublished], in: samples)
        try expectOrdered([.stdoutClosed, .resultReady], in: samples)
        try expectOrdered([.stderrClosed, .resultReady], in: samples)
        #expect(!samples.contains { $0.phase == .deadlineFired || $0.phase == .outputDrainDeadlineFired })
        expectBoundedMonotonic(samples)
    }

    @Test func recordsValidationAndLaunchFailuresSeparately() async throws {
        let missing = CommandExecutionTiming()
        let unavailable = CommandRequest(executable: URL(fileURLWithPath: "/missing-\(UUID().uuidString)"), arguments: [])
        do {
            _ = try await ProcessCommandRunner().run(unavailable, timing: missing)
            Issue.record("Expected validation failure")
        } catch let error as ToolkitError {
            #expect(error.kind == .toolMissing)
        }
        try expectOrdered([.runnerEntered, .validationStarted, .validationFailed], in: missing.samples)
        #expect(!missing.samples.contains { $0.phase == .launchStarted })

        let launch = CommandExecutionTiming()
        let request = CommandRequest(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [],
                                     workingDirectory: URL(fileURLWithPath: "/missing-\(UUID().uuidString)"))
        do {
            _ = try await ProcessCommandRunner().run(request, timing: launch)
            Issue.record("Expected launch failure")
        } catch let error as ToolkitError {
            #expect(error.kind == .toolMissing)
        }
        try expectOrdered([.validationCompleted, .launchStarted, .launchFailed], in: launch.samples)
        #expect(!launch.samples.contains { $0.phase == .deadlineScheduled })
        expectBoundedMonotonic(missing.samples)
        expectBoundedMonotonic(launch.samples)
    }

    @Test func concurrentCommandsKeepIndependentSingleUseObservations() async throws {
        let first = CommandExecutionTiming()
        let second = CommandExecutionTiming()
        let success = CommandRequest(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], timeout: nil)
        let failure = CommandRequest(executable: URL(fileURLWithPath: "/missing-\(UUID().uuidString)"), arguments: [])
        async let result = ProcessCommandRunner().run(success, timing: first)
        do {
            _ = try await ProcessCommandRunner().run(failure, timing: second)
            Issue.record("Expected validation failure")
        } catch let error as ToolkitError {
            #expect(error.kind == .toolMissing)
        }
        #expect(try await result.succeeded)
        #expect(!first.samples.contains { $0.phase == .validationFailed || $0.phase == .deadlineScheduled })
        #expect(!second.samples.contains { $0.phase == .launchStarted })
        let before = first.samples
        do {
            _ = try await ProcessCommandRunner().run(success, timing: first)
            Issue.record("Expected reused observation rejection")
        } catch let error as ToolkitError {
            #expect(error.kind == .internalInconsistency)
        }
        #expect(first.samples == before)
        expectBoundedMonotonic(first.samples)
        expectBoundedMonotonic(second.samples)
    }

    @Test func acceptedDeadlinePreservesCapturedTimesAndChronologicalSnapshots() throws {
        let timing = CommandExecutionTiming()
        try timing.begin()
        let entered = DispatchTime.now()
        // Another callback can publish a later stamp before the timeout acquires its lock.
        timing.record(.processConfigured)
        let acquired = DispatchTime.now()
        timing.recordDeadline(callbackEnteredAt: entered, lockAcquiredAt: acquired)
        let samples = timing.samples
        try expectOrdered([.runnerEntered, .deadlineCallbackEntered, .processConfigured,
                           .deadlineLockAcquired, .deadlineFired], in: samples)
        let entry = try #require(samples.first { $0.phase == .deadlineCallbackEntered })
        let lock = try #require(samples.first { $0.phase == .deadlineLockAcquired })
        #expect(lock.elapsedNanoseconds - entry.elapsedNanoseconds == acquired.uptimeNanoseconds - entered.uptimeNanoseconds)
        timing.recordDeadline(callbackEnteredAt: DispatchTime.now(), lockAcquiredAt: DispatchTime.now())
        #expect(timing.samples == samples)
        expectBoundedMonotonic(samples)
    }

    private func expectOrdered(_ phases: [CommandExecutionTiming.Phase], in samples: [CommandExecutionTiming.Sample]) throws {
        var previous: UInt64 = 0
        for phase in phases {
            let sample = try #require(samples.first { $0.phase == phase })
            #expect(sample.elapsedNanoseconds >= previous)
            previous = sample.elapsedNanoseconds
        }
    }

    private func expectBoundedMonotonic(_ samples: [CommandExecutionTiming.Sample]) {
        #expect(samples.count <= CommandExecutionTiming.Phase.allCases.count)
        #expect(Set(samples.map(\.phase)).count == samples.count)
        #expect(zip(samples, samples.dropFirst()).allSatisfy { $0.elapsedNanoseconds <= $1.elapsedNanoseconds })
    }
}
