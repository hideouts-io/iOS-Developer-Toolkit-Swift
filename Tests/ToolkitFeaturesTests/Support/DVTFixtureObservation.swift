import Dispatch
import Foundation
import ToolkitCore

/// Closed, bounded observations only. No command, path, identifier, output or error text is kept.
struct DVTFixtureObservation: Sendable {
    enum Phase: String, Sendable {
        case commandEntered, commandCreated, readyWaitEntered, readyWaitReturned, readyWaitThrew
        case stopEntered, controlWritten, acknowledgementReturned
        case taskJoinEntered, taskJoined, controlClosed, finished
    }
    enum Kind: String, Sendable {
        case none, timedOut, cancelled, commandFailed, fileSystem, protocolViolation
        case internalInconsistency, toolMissing, permissionDenied, other

        static func classify(_ error: (any Error)?) -> Self {
            guard let error else { return .none }
            if error is CancellationError { return .cancelled }
            guard let error = error as? ToolkitError else { return .other }
            switch error.kind {
            case .timedOut: return .timedOut
            case .cancelled: return .cancelled
            case .commandFailed: return .commandFailed
            case .fileSystem: return .fileSystem
            case .protocolViolation: return .protocolViolation
            case .internalInconsistency: return .internalInconsistency
            case .toolMissing: return .toolMissing
            case .permissionDenied: return .permissionDenied
            default: return .other
            }
        }
    }
    enum FailureOrigin: String, Sendable { case none, `protocol`, stream, unexpectedExit }
    enum StopPhase: String, Sendable { case none, controlWrite, acknowledgement, naturalExit, storedFailure, controlClose }
    enum StopResult: String, Sendable { case none, pending, success, failure }
    /// No result event may be available even when runner stamps prove actual process exit.
    enum Termination: String, Sendable { case none, exit, signal }
    enum Publication: String, Sendable { case startup, stopped }

    struct ProducerState: Sendable {
        let ready: Bool
        let announced: Bool
        let emitted: Int
        let finished: Bool
        let ended: Bool
        let stdoutBytes: Int
        let stderrBytes: Int
        let termination: Termination
        let naturalExit: Bool
        let failureKind: Kind
        let failureOrigin: FailureOrigin
        let stopResult: StopResult
    }
    struct Sample: Sendable {
        let phase: Phase
        let elapsedNanoseconds: UInt64
    }
    struct Snapshot: Sendable {
        let command: [CommandExecutionTiming.Sample]
        let phases: [Sample]
        let caught: Kind
        let stopKind: Kind
        let closeKind: Kind
        let failedAt: StopPhase
        let joined: Bool
        let closed: Bool
        let producer: ProducerState?
        let startup: ProducerState?
    }
    private struct Storage {
        var phases: [Sample] = []
        var publishedPhases: [Phase] = []
        var publishedCommand: [CommandExecutionTiming.Phase] = []
        var publications: [Publication] = []
        var caught: Kind = .none
        var stopKind: Kind = .none
        var closeKind: Kind = .none
        var failedAt: StopPhase = .none
        var joined = false
        var closed = false
        var producer: ProducerState?
        var startup: ProducerState?
    }

    let commandTiming: CommandExecutionTiming
    private let origin: UInt64
    private let storage: LockedValue<Storage>

    init() {
        commandTiming = CommandExecutionTiming()
        origin = DispatchTime.now().uptimeNanoseconds
        storage = LockedValue(Storage())
    }

    var snapshot: Snapshot {
        let value = storage.current
        return Snapshot(command: commandTiming.samples, phases: value.phases, caught: value.caught,
                        stopKind: value.stopKind, closeKind: value.closeKind, failedAt: value.failedAt, joined: value.joined,
                        closed: value.closed, producer: value.producer, startup: value.startup)
    }

    func record(_ phase: Phase) {
        let elapsed = DispatchTime.now().uptimeNanoseconds - origin
        storage.withLock { value in
            if !value.phases.contains(where: { $0.phase == phase }) {
                value.phases.append(Sample(phase: phase, elapsedNanoseconds: elapsed))
            }
            if phase == .taskJoined { value.joined = true }
            if phase == .controlClosed { value.closed = true }
        }
    }

    func readinessFailed(_ error: any Error) {
        storage.withLock { $0.caught = Kind.classify(error) }
        record(.readyWaitThrew)
    }

    func stopFailed(_ error: any Error, at phase: StopPhase) {
        storage.withLock { value in
            if phase == .controlClose { value.closeKind = Kind.classify(error) }
            if value.stopKind == .none {
                value.stopKind = Kind.classify(error)
                value.failedAt = phase
            }
        }
    }

    /// Two snapshots at most; every timing phase is printed once, outside either state lock.
    func publish(_ publication: Publication, producer: ProducerState) {
        let command = commandTiming.samples
        let delta = storage.withLock { value -> ([CommandExecutionTiming.Sample], [Sample], Snapshot)? in
            guard !value.publications.contains(publication) else { return nil }
            value.publications.append(publication)
            value.producer = producer
            if publication == .startup { value.startup = producer }
            let commandDelta = command.filter { !value.publishedCommand.contains($0.phase) }
            let phaseDelta = value.phases.filter { !value.publishedPhases.contains($0.phase) }
            value.publishedCommand += commandDelta.map(\.phase)
            value.publishedPhases += phaseDelta.map(\.phase)
            let snapshot = Snapshot(command: command, phases: value.phases, caught: value.caught,
                                    stopKind: value.stopKind, closeKind: value.closeKind, failedAt: value.failedAt, joined: value.joined,
                                    closed: value.closed, producer: producer, startup: value.startup)
            return (commandDelta, phaseDelta, snapshot)
        }
        guard let (commandDelta, phaseDelta, snapshot) = delta else { return }
        for sample in commandDelta {
            print("[dvt timing] scope=producer_runner stage=\(sample.phase.rawValue) elapsed_ns=\(sample.elapsedNanoseconds)")
        }
        for sample in phaseDelta {
            print("[dvt timing] scope=producer_wrapper stage=\(sample.phase.rawValue) elapsed_ns=\(sample.elapsedNanoseconds)")
        }
        let name = publication.rawValue
        print("[dvt producer] snap=\(name) ready=\(producer.ready) announced=\(producer.announced) emitted=\(producer.emitted) finished=\(producer.finished) ended=\(producer.ended)")
        print("[dvt producer] snap=\(name) stdout_bytes=\(producer.stdoutBytes) stderr_bytes=\(producer.stderrBytes) termination=\(producer.termination.rawValue) natural_exit=\(producer.naturalExit)")
        print("[dvt producer] snap=\(name) caught=\(snapshot.caught.rawValue) stored=\(producer.failureKind.rawValue) origin=\(producer.failureOrigin.rawValue)")
        print("[dvt producer] snap=\(name) stop=\(producer.stopResult.rawValue) at=\(snapshot.failedAt.rawValue) kind=\(snapshot.stopKind.rawValue) joined=\(snapshot.joined) closed=\(snapshot.closed) close_kind=\(snapshot.closeKind.rawValue)")
    }
}
