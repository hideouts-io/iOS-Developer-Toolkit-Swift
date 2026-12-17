import Dispatch
import Foundation

/// One command's bounded monotonic lifecycle stamps. Copies share the same observation;
/// create a fresh value for each run. No request, output, path, or error data is retained.
package struct CommandExecutionTiming: Sendable {
    package enum Phase: String, CaseIterable, Sendable {
        case runnerEntered, executionAllocated
        case validationStarted, validationCompleted, validationFailed
        case processConfigured, launchStarted, launchReturned, launchFailed
        case deadlineScheduled, deadlineCallbackEntered, deadlineLockAcquired, deadlineFired, cancellationRequested
        case terminationRequested, terminationSignalReturned, forceTerminationRequested
        case processTerminated, stdoutClosed, stderrClosed, outputDrainDeadlineFired
        case resultReady, resultPublished
    }

    package struct Sample: Sendable, Equatable {
        package let phase: Phase
        package let elapsedNanoseconds: UInt64
    }

    private struct State {
        var claimed = false
        var samples: [Sample] = []
    }

    private let origin: UInt64
    private let state: LockedValue<State>

    package init() {
        origin = DispatchTime.now().uptimeNanoseconds
        state = LockedValue(State())
    }

    package var elapsedNanoseconds: UInt64 {
        DispatchTime.now().uptimeNanoseconds - origin
    }

    /// Accepted deadline observations can be committed after another callback's later stamp.
    package var samples: [Sample] {
        state.current.samples.sorted { $0.elapsedNanoseconds < $1.elapsedNanoseconds }
    }

    func begin() throws {
        try state.withLock { value in
            guard !value.claimed else {
                throw ToolkitError(.internalInconsistency, message: "Command timing observation was already used.",
                                   recovery: "Create a separate timing observation for each command.")
            }
            value.claimed = true
            value.samples.append(Sample(phase: .runnerEntered, elapsedNanoseconds: elapsedNanoseconds))
        }
    }

    /// First occurrence only: storage is bounded by Phase.allCases.count, even if callbacks repeat.
    func record(_ phase: Phase) {
        state.withLock { value in
            guard !value.samples.contains(where: { $0.phase == phase }) else { return }
            value.samples.append(Sample(phase: phase, elapsedNanoseconds: elapsedNanoseconds))
        }
    }

    /// Called only for an effective timeout while the execution lock is held. Capture entry
    /// and acquisition before this call; the final stamp also includes waiting for this recorder.
    func recordDeadline(callbackEnteredAt: DispatchTime, lockAcquiredAt: DispatchTime) {
        state.withLock { value in
            let samples = [
                Sample(phase: .deadlineCallbackEntered, elapsedNanoseconds: callbackEnteredAt.uptimeNanoseconds - origin),
                Sample(phase: .deadlineLockAcquired, elapsedNanoseconds: lockAcquiredAt.uptimeNanoseconds - origin),
                Sample(phase: .deadlineFired, elapsedNanoseconds: elapsedNanoseconds),
            ]
            for sample in samples where !value.samples.contains(where: { $0.phase == sample.phase }) {
                value.samples.append(sample)
            }
        }
    }
}
