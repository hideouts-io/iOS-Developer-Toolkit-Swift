import Dispatch
import Foundation

/// One command's bounded monotonic lifecycle stamps. Copies share the same observation;
/// create a fresh value for each run. No request, output, path, or error data is retained.
package struct CommandExecutionTiming: Sendable {
    package enum Phase: String, CaseIterable, Sendable {
        case runnerEntered, executionAllocated
        case validationStarted, validationCompleted, validationFailed
        case processConfigured, launchStarted, launchReturned, launchFailed
        case deadlineScheduled, deadlineFired, cancellationRequested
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

    package var samples: [Sample] { state.current.samples }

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
}
