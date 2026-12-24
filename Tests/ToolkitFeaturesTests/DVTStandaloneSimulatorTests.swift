import Foundation
import Testing
import DeviceKit
import ToolkitCore
import ToolkitFeatures

@Suite("Strict DVT simulator capture (opt-in)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["IDT_DVT_SIMULATOR_TESTS"] == "1"))
struct DVTStandaloneSimulatorTests {
    @Test(.timeLimit(.minutes(20))) func recordsKnownStructuredTraffic() async throws {
        let client = SimulatorClient()
        var phase = "metadata"
        print("[dvt validation] phase=metadata started")
        let record: SimulatorRecord
        do {
            let records = try await client.list()
            record = try #require(records.first { $0.isAvailable && $0.device.family == .iPhone }, "No available iPhone simulator")
        } catch { Self.report(error, phase: phase); throw error }
        let target = record.device.target
        let wasBooted = record.state == .booted
        var directory: URL?
        var traffic: DVTFixtureTraffic?
        var producerStartAttempted = false
        var bootAttempted = false
        var failure: (any Error)?
        var dataRows = 0
        var knownRows = 0
        var structuredKnownRows = 0
        do {
            let runtime = try #require(record.runtime, "Simulator runtime metadata is required")
            let version = try #require(runtime.version)
            let build = try #require(runtime.buildVersion)
            let validVersion = (1...24).contains(version.utf8.count) && version.range(of: #"^[0-9]+(?:\.[0-9]+)*$"#, options: .regularExpression) != nil
            let validBuild = (1...24).contains(build.utf8.count) && build.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
            try #require(validVersion && validBuild && runtime.isAvailable, "Runtime metadata is invalid")
            print("[dvt validation] runtime_version=\(version) runtime_build=\(build)")
            print("[dvt validation] phase=metadata completed")
            phase = "compile"
            print("[dvt validation] phase=compile started")
            let work = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-standalone")
            directory = work
            let producer = try await RealSimulatorTests.buildDVTProducer(in: work)
            print("[dvt validation] phase=compile completed")
            phase = "boot"
            print("[dvt validation] phase=boot started")
            bootAttempted = true
            try await client.boot(target)
            print("[dvt validation] phase=boot completed")
            phase = "producer"
            print("[dvt validation] phase=producer started")
            let control = work.appendingPathComponent("producer-control")
            try SecureFileIO.writeNewFile(Data("R".utf8), to: control, mode: 0o600)
            let request = try XcodeTool.simctl.request(["spawn", target.udid, producer.path], timeout: 660, displayName: "DVT fixture traffic")
            producerStartAttempted = true
            let fixture = try await DVTFixtureTraffic.start(request: request, control: control, runner: ProcessCommandRunner())
            traffic = fixture
            print("[dvt diagnostic] phase=producer ready=true emitted=\(fixture.confirmedEmissions)")
            print("[dvt validation] phase=producer completed")
            phase = "capture"
            print("[dvt validation] phase=capture started")
            let trace = work.appendingPathComponent("logging.trace")
            let progress = LockedValue(DVTStandaloneProgress())
            let runner = DVTStandaloneRunner(runner: DVTDiagnosticRunner(runner: ProcessCommandRunner(), fixtureTraffic: fixture), progress: progress)
            for try await chunk in CollectedLogs.stream(.dvt, target: target, seconds: 3, artifact: trace, runner: runner) {
                if !chunk.spoolBytes.isEmpty {
                    dataRows += chunk.lines.filter { $0.level != "note" }.count
                    let known = chunk.lines.filter { $0.level != "note" && $0.subsystem == DVTFixtureProgram.subsystem && $0.message.hasPrefix(DVTFixtureProgram.messagePrefix) }
                    knownRows += known.count
                    structuredKnownRows += known.filter { $0.timestamp != nil && $0.process != nil && $0.subsystem != nil }.count
                }
            }
            let tracePresent = FileManager.default.fileExists(atPath: trace.path)
            let completed = progress.current
            try #require(tracePresent && completed.tocVerified && completed.exportVerified, "TOC and export must complete")
            try #require(dataRows > 10 && knownRows > 10 && structuredKnownRows > 10, "Known structured log traffic is required")
            print("[dvt validation] phase=capture completed")
        } catch { Self.report(error, phase: phase); failure = error }
        print("[dvt validation] phase=cleanup started")
        var producerStopped = !producerStartAttempted
        var cleanupCompleted = !producerStartAttempted || traffic != nil
        if !cleanupCompleted { print("[dvt validation] phase=cleanup failed") }
        if let traffic {
            do { try await traffic.stop(); producerStopped = true }
            catch { cleanupCompleted = false; failure = Self.retain(error, primary: failure) }
        }
        if bootAttempted && !wasBooted {
            do { try await client.shutdown(target) }
            catch { cleanupCompleted = false; failure = Self.retain(error, primary: failure) }
        }
        // Retain owned files if producer exit could not be verified.
        if let directory, producerStopped {
            do { try FileManager.default.removeItem(at: directory) }
            catch { cleanupCompleted = false; failure = Self.retain(error, primary: failure) }
        }
        if cleanupCompleted { print("[dvt validation] phase=cleanup completed") }
        if let failure { throw failure }
        print("[dvt validation] toc_verified=true export_verified=true")
        print("[dvt validation] content_verified=true data_rows=\(dataRows) known_rows=\(knownRows) structured_known_rows=\(structuredKnownRows)")
    }

    private static func report(_ error: any Error, phase: String) {
        print("[dvt validation] phase=\(phase) failed")
        print("[dvt validation] failure_kind=\((error as? ToolkitError)?.kind.rawValue ?? "other")")
    }

    private static func retain(_ error: any Error, primary: (any Error)?) -> any Error {
        report(error, phase: "cleanup")
        if let primary { Issue.record(error); return primary }
        return error
    }
}

private struct DVTStandaloneProgress {
    var tocVerified = false
    var exportVerified = false
}

private struct DVTStandaloneRunner: CommandRunning {
    let runner: DVTDiagnosticRunner
    let progress: LockedValue<DVTStandaloneProgress>

    func run(_ request: CommandRequest) async throws -> CommandResult {
        let result = try await runner.run(request)
        if request.arguments.starts(with: ["xctrace", "export"]), request.arguments.contains("--toc"), result.succeeded {
            let verified = DVTDiagnosticRunner.contentsStartDateVerified(request)
            progress.withLock { $0.tocVerified = verified }
        }
        if request.arguments.starts(with: ["xctrace", "export"]), request.arguments.contains("--xpath"), result.succeeded {
            progress.withLock { $0.exportVerified = true }
        }
        return result
    }

    func stream(_ request: CommandRequest) -> AsyncThrowingStream<CommandStreamEvent, Error> { runner.stream(request) }

}
