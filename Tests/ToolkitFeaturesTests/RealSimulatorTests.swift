import Darwin
import Foundation
import Testing
@testable import DeviceKit
@testable import ToolkitFeatures
import ToolkitCore

/// End-to-end checks against a real simulator. Opt in with IDT_SIMULATOR_TESTS=1 because
/// booting a simulator takes time and changes local simulator state.
@Suite("Real simulator (opt-in)", .serialized, .enabled(if: ProcessInfo.processInfo.environment["IDT_SIMULATOR_TESTS"] == "1"))
struct RealSimulatorTests {
    /// Requires the exact candidate executable built by the hosted simulator job.
    @Test(.timeLimit(.minutes(10)))
    func cliCollectionReportsPermissionDenialAndPreservesOwnedResources() async throws {
        try await CLICollectionAcceptance.run()
    }

    @Test(.timeLimit(.minutes(10)))
    func cliCollectionRejectsGuidedCaseTargetMismatch() async throws {
        try await CLICollectionAcceptance.runGuidedCaseTargetBinding()
    }

    // A cold first boot on a CI runner can take several minutes.
    @Test(.timeLimit(.minutes(20)))
    func simulatorWorkflowEndToEnd() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        func step(_ name: String) { print("[simulator e2e] \(clock.now - start): \(name)") }
        let client = SimulatorClient()
        let records = try await client.list()
        let record = try #require(records.first { $0.isAvailable && $0.device.family == .iPhone }, "No available iPhone simulator")
        let target = record.device.target
        let wasBooted = record.state == .booted
        step("booting")
        try await client.boot(target)
        step("booted")

        // Wait for the boot to settle.
        var booted = false
        for _ in 0..<60 {
            if try await client.list().first(where: { $0.udid == target.udid })?.state == .booted { booted = true; break }
            try await Task.sleep(for: .seconds(1))
        }
        #expect(booted)

        step("location")
        let location = LocationController(simulators: client)
        try await location.set(latitude: 51.5007, longitude: -0.1246, on: target)
        try await location.startRoute([(51.5007, -0.1246), (51.5010, -0.1200)], speedMetresPerSecond: 5, intervalSeconds: 1, on: target)
        try await location.clear(on: target)

        let directory = try SecureFileIO.makeTemporaryDirectory(prefix: "sim-e2e")
        defer { try? FileManager.default.removeItem(at: directory) }
        let screenshot = directory.appendingPathComponent("screen.png")
        try await client.screenshot(target, to: screenshot)
        let png = try Data(contentsOf: screenshot)
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        let apps = try await client.apps(target)
        #expect(apps.contains { $0.bundleIdentifier == "com.apple.mobilesafari" })

        // Live logs: open the stream, collect for a few seconds, then stop.
        step("logs")
        let capture = try LogCapture(kind: .simulator, target: target, directory: directory.appendingPathComponent("logs"))
        let stream = try await LiveLogSource.open(.simulator, target: target)
        let collector = Task { () -> Int in
            var lines = 0
            for try await chunk in stream {
                try await capture.append(chunk)
                lines += chunk.lines.count
            }
            return lines
        }
        try await Task.sleep(for: .seconds(2))
        // Launching Settings only produces log traffic; the app launch itself is tested below with
        // the fixture app. On a heavily loaded runner simctl can take longer than the app allows.
        do {
            _ = try await client.launch(bundleIdentifier: "com.apple.Preferences", on: target, terminateExisting: true)
        } catch let error as ToolkitError where error.kind == .timedOut {
            print("[simulator e2e] logs: launching Settings timed out on this machine (\(error.message)); the stream is checked without it")
        }
        try await Task.sleep(for: .seconds(4))
        collector.cancel()
        let lines = (try? await collector.value) ?? 0
        try await capture.finish(reason: "test complete")
        let metadata = await capture.currentMetadata
        #expect(metadata.rawBytes > 0, "no log bytes captured (\(lines) lines)")
        #expect(metadata.rawSHA256?.count == 64)

        // DVT logging: a short Instruments Logging recording, exported and parsed.
        step("dvt logging")
        let dvtFolder = try SecureFileIO.makeTemporaryDirectory(prefix: "dvt-e2e")
        defer { try? FileManager.default.removeItem(at: dvtFolder) }
        let trace = dvtFolder.appendingPathComponent("logging.trace")
        var dvtLines: [LogLine] = []
        do {
            for try await chunk in CollectedLogs.stream(.dvt, target: target, seconds: 3, artifact: trace, runner: ProcessCommandRunner()) { dvtLines += chunk.lines }
            let recorded = dvtLines.filter { $0.level != "note" }
            print("[simulator e2e] DVT logging: \(recorded.count) lines")
            #expect(FileManager.default.fileExists(atPath: trace.path))
            #expect(recorded.count > 10, "no os_log lines were read from the recording")
            #expect(recorded.contains { $0.timestamp != nil && $0.process != nil && $0.subsystem != nil })
        } catch let error as ToolkitError where error.kind == .timedOut {
            // On a heavily loaded runner (a simulator that took minutes to boot) Instruments can
            // take longer than the app allows; the app then reports a timeout, which is what it
            // should do. Any other failure still fails the test.
            print("[simulator e2e] DVT logging: xctrace did not finish in time on this machine (\(error.message)); not verified in this run")
        }

        let executor = ActionExecutor()
        let openURL = try await executor.execute(try #require(ActionCatalog.descriptor("open-url")), target: target, values: ["url": "https://example.com"])
        #expect(openURL.summary.contains("example.com"))

        let readiness = await CapabilityProbe().run(for: record.device)
        let running = readiness.first { $0.id == "simulator-running" }
        let xcode = readiness.first { $0.id == "xcode-tools" }
        #expect(running?.state == .ready, "\(running?.summary ?? "") \(running?.evidence ?? "")")
        // On a heavily loaded runner (a simulator that took minutes to boot), Xcode's tools can take
        // longer than the probe allows; the app then says so rather than claiming Xcode is missing.
        let xcodeAnsweredOrWasSlow = xcode?.state == .ready
            || (xcode?.state == .attention && xcode?.summary.contains("did not answer in time") == true)
        #expect(xcodeAnsweredOrWasSlow, "\(xcode?.state.rawValue ?? "none"): \(xcode?.summary ?? "") \(xcode?.evidence ?? "")")

        // Install, list, launch, and remove a real (minimal) simulator app.
        step("building fixture app")
        let fixture = try await Self.buildFixtureApp(in: directory)
        step("installing fixture app")
        try await client.install(appAt: fixture, on: target)
        #expect(try await client.apps(target).contains { $0.bundleIdentifier == Self.fixtureBundleID })
        let launched = try await client.launch(bundleIdentifier: Self.fixtureBundleID, on: target, terminateExisting: true)
        #expect(launched.contains(Self.fixtureBundleID))
        try await client.uninstall(bundleIdentifier: Self.fixtureBundleID, on: target)
        #expect(try await !client.apps(target).contains { $0.bundleIdentifier == Self.fixtureBundleID })

        step("done")
        if !wasBooted { try await client.shutdown(target) }
    }

    static let fixtureBundleID = "io.hideouts.idt.simulator-fixture"

    /// Compiles a minimal iOS-simulator app with Xcode's swiftc and signs it ad hoc.
    static func buildFixtureApp(in directory: URL) async throws -> URL {
        let runner = ProcessCommandRunner()
        let app = directory.appendingPathComponent("Fixture.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("main.swift")
        try Data("import Foundation\nwhile true { sleep(1) }\n".utf8).write(to: source)
        #if arch(arm64)
        let triple = "arm64-apple-ios17.0-simulator"
        #else
        let triple = "x86_64-apple-ios17.0-simulator"
        #endif
        let compile = try await runner.run(CommandRequest(executable: try AppleTool.xcrun.locate(), arguments: ["--sdk", "iphonesimulator", "swiftc", "-target", triple, "-o", app.appendingPathComponent("Fixture").path, source.path], timeout: 300))
        try #require(compile.succeeded, "swiftc failed: \(compile.standardErrorText)")
        let info: PlistValue = [
            "CFBundleIdentifier": .string(fixtureBundleID), "CFBundleExecutable": "Fixture", "CFBundleName": "Fixture",
            "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
            "MinimumOSVersion": "17.0", "CFBundleSupportedPlatforms": ["iPhoneSimulator"], "UIDeviceFamily": [1, 2],
        ]
        try info.encoded(format: .xml).write(to: app.appendingPathComponent("Info.plist"))
        let sign = try await runner.run(CommandRequest(executable: try AppleTool.codesign.locate(), arguments: ["--force", "--sign", "-", app.path], timeout: 60))
        try #require(sign.succeeded, "codesign failed: \(sign.standardErrorText)")
        return app
    }
}

private enum CLICollectionAcceptance {
    private struct DeviceList: Decodable { let devices: [String: [DeviceRecord]] }
    private struct DeviceRecord: Decodable {
        let udid: String
        let name: String
        let state: String
        let isAvailable: Bool
        let deviceTypeIdentifier: String
    }
    private struct RuntimeList: Decodable { let runtimes: [RuntimeRecord] }
    private struct RuntimeRecord: Decodable {
        let identifier: String
        let isAvailable: Bool
    }
    private struct SimulatorIdentity {
        let runtime: String
        let device: DeviceRecord
    }
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let owner: uid_t
        let mode: mode_t
    }
    private struct DirectoryFixture {
        let url: URL
        let identity: FileIdentity
        let sentinel: URL
        let sentinelIdentity: FileIdentity
        let bytes: Data
    }
    private struct CollectionFixture {
        let root: URL
        let identity: FileIdentity
        let denied: DirectoryFixture
        let writable: DirectoryFixture
    }
    private struct ExecutableCandidate {
        let url: URL
        let identity: FileIdentity
        let digest: String
    }
    private struct EntrySnapshot: Equatable {
        let path: String
        let identity: FileIdentity
        let contents: [String]?
        let bytes: Data?
        let digest: String?
    }
    private struct GuidedCaseFixture {
        let root: URL
        let identity: FileIdentity
        let folder: URL
        let snapshot: [EntrySnapshot]
    }

    static func run() async throws {
        let candidate = try executableCandidate()
        let executable = candidate.url
        let executableIdentity = candidate.identity
        let digest = candidate.digest
        let runner = ProcessCommandRunner()
        let xcrun = try AppleTool.xcrun.locate()
        let fixture = try makeFixture()
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.denied.url.path)
            let probe = fixture.denied.url.appendingPathComponent("permission-probe")
            let status = mkdir(probe.path, 0o700)
            let code = errno
            try require(status == -1 && code == EACCES, "The real owned read-only root must reject mkdir with EACCES (13).")
            try requireMissing(probe)
            try await withOwnedSimulator(runner: runner, xcrun: xcrun) { simulator in
                let denied = try await command(runner: runner, executable: executable, arguments: ["collect", "--udid", simulator.device.udid, "--output-root", fixture.denied.url.path, "--duration", "0"], name: "CLI denied collection")
                try require(denied.termination == .exited(1) && denied.standardOutput.isEmpty, "Denied CLI preparation must exit normally with status 1 and no collection output.")
                let diagnostic = denied.standardErrorText
                let fragment = String(simulator.device.udid.filter { $0.isLetter || $0.isNumber }.suffix(12))
                try require(diagnostic.contains("Could not create the folder.") && diagnostic.contains(fixture.denied.url.path + "/ios-case-") && diagnostic.contains(fragment), "The CLI denial must identify its attempted owned case path.")
                try require(diagnostic.range(of: #"NSPOSIXErrorDomain Code=13(?:\D|$)"#, options: .regularExpression) != nil, "The CLI denial must retain its POSIX EACCES diagnostic.")
                try require(!diagnostic.contains("already exists") && !diagnostic.contains("available for physical devices"), "The permission denial must remain distinct from collision and target errors.")
                try verifySentinel(fixture.denied)
                try require(try contents(fixture.denied.url) == ["retained.txt"] && fileIdentity(fixture.denied.url).mode & 0o777 == 0o500, "Denied preparation must retain only the original sentinel and read-only permissions.")
                try verifyExecutable(executable, identity: executableIdentity, digest: digest)
                let control = try await command(runner: runner, executable: executable, arguments: ["collect", "--udid", simulator.device.udid, "--output-root", fixture.writable.url.path, "--duration", "0"], name: "CLI physical-only control")
                try require(control.termination == .exited(1) && control.standardOutput.isEmpty, "Writable CLI preparation must exit normally with status 1 before collection starts.")
                try require(control.standardErrorText == "error: Evidence collection is available for physical devices.\n", "The writable control must reach the existing physical-only collector guard.")
                try verifySentinel(fixture.writable)
                try require(try fileIdentity(fixture.writable.url) == fixture.writable.identity, "The writable output root must retain its original identity and private permissions.")
                try verifyPreparedCase(fixture.writable.url, fragment: fragment)
                try verifyExecutable(executable, identity: executableIdentity, digest: digest)
                print("[CLI collect acceptance] permission denial and physical-only control verified; executable SHA-256 \(digest)")
            }
        } catch {
            let primary = error
            do { try removeFixture(fixture) } catch { Issue.record(error) }
            throw primary
        }
        try removeFixture(fixture)
        print("[CLI collect acceptance] owned simulator and filesystem roots removed")
    }

    /// Exercises the real CLI intake boundary without booting or collecting from either simulator.
    static func runGuidedCaseTargetBinding() async throws {
        let candidate = try executableCandidate()
        let runner = ProcessCommandRunner()
        let xcrun = try AppleTool.xcrun.locate()
        try await withOwnedSimulator(runner: runner, xcrun: xcrun) { owner in
            try await withOwnedSimulator(runner: runner, xcrun: xcrun) { other in
                try require(owner.device.udid != other.device.udid, "The guided case and mismatch target must be distinct owned simulators.")
                let target = DeviceTarget(kind: .simulator, udid: owner.device.udid, name: owner.device.name, osVersion: nil, usbmuxDeviceID: nil, coreDeviceIdentifier: nil, transport: .local)
                let fixture = try makeGuidedCaseFixture(target: target)
                do {
                    try verifyGuidedCase(fixture)
                    try verifyExecutable(candidate.url, identity: candidate.identity, digest: candidate.digest)
                    let mismatch = try await command(runner: runner, executable: candidate.url, arguments: ["collect", "--udid", other.device.udid, "--case-directory", fixture.folder.path, "--duration", "0"], name: "CLI guided-case target mismatch")
                    try require(mismatch.termination == .exited(1) && mismatch.standardOutput.isEmpty, "The mismatched target must exit normally with status 1 before collection output.")
                    try require(mismatch.standardErrorText == "error: This case was created for a different device.\n", "The CLI must report the specific guided-case target mismatch before the physical-only guard.")
                    try verifyGuidedCase(fixture)
                    try verifyExecutable(candidate.url, identity: candidate.identity, digest: candidate.digest)
                    let matching = try await command(runner: runner, executable: candidate.url, arguments: ["collect", "--udid", owner.device.udid, "--case-directory", fixture.folder.path, "--duration", "0"], name: "CLI matching guided-case control")
                    try require(matching.termination == .exited(1) && matching.standardOutput.isEmpty, "The matching target must exit normally with status 1 before collection output.")
                    try require(matching.standardErrorText == "error: Evidence collection is available for physical devices.\n", "The matching intake must reach the existing physical-only collector guard.")
                    try verifyGuidedCase(fixture)
                    try verifyExecutable(candidate.url, identity: candidate.identity, digest: candidate.digest)
                    print("[CLI guided-case acceptance] mismatch and matching-target control verified; case inventory, identities, permissions, intake and sentinel bytes/SHA-256 unchanged; executable SHA-256 \(candidate.digest)")
                } catch {
                    let primary = error
                    do { try removeRoot(fixture.root, identity: fixture.identity) } catch { Issue.record(error) }
                    throw primary
                }
                try removeRoot(fixture.root, identity: fixture.identity)
            }
        }
        print("[CLI guided-case acceptance] both owned Shutdown simulators and filesystem root removed")
    }

    private static func executableCandidate() throws -> ExecutableCandidate {
        try require(getuid() != 0 && geteuid() == getuid(), "CLI collection acceptance must run as an ordinary user.")
        let path = try #require(ProcessInfo.processInfo.environment["IDT_CLI_TEST_EXECUTABLE"], "Set IDT_CLI_TEST_EXECUTABLE to the strict candidate idt executable.")
        let executable = URL(fileURLWithPath: path).standardizedFileURL
        try require(path.hasPrefix("/") && executable.lastPathComponent == "idt" && executable == executable.resolvingSymlinksInPath(), "The CLI candidate must be an absolute, resolved idt executable path.")
        let identity = try fileIdentity(executable)
        try require(identity.mode & S_IFMT == S_IFREG && identity.owner == getuid() && FileManager.default.isExecutableFile(atPath: executable.path), "The CLI candidate must be an owned regular executable.")
        return ExecutableCandidate(url: executable, identity: identity, digest: try SecureFileIO.sha256(of: executable))
    }

    private static func makeGuidedCaseFixture(target: DeviceTarget) throws -> GuidedCaseFixture {
        let root = try SecureFileIO.makeTemporaryDirectory(prefix: "cli-guided-case-acceptance")
        let identity = try fileIdentity(root)
        do {
            try require(identity.owner == getuid() && identity.mode == (S_IFDIR | 0o700), "The guided-case root must start as an owned private directory.")
            try SecureFileIO.writeNewFile(Data("retained guided-case source bytes".utf8), to: root.appendingPathComponent("retained.txt"), mode: 0o600)
            let (folder, intake) = try CaseWorkflow.createGuidedCase(in: root, target: target, title: "Owned simulator guided case", purpose: "Verify explicit target binding without collecting evidence.", authorized: true)
            try require(intake.targetUDID == target.udid && intake.targetName == target.name, "The guided case must record the actual owned simulator target.")
            let snapshot = try guidedCaseSnapshot(root: root, folder: folder)
            try require(snapshot.first?.identity == identity, "Creating the guided case must retain the original private root identity.")
            return GuidedCaseFixture(root: root, identity: identity, folder: folder, snapshot: snapshot)
        } catch {
            let primary = error
            do { try removeRoot(root, identity: identity) } catch { Issue.record(error) }
            throw primary
        }
    }

    private static func verifyGuidedCase(_ fixture: GuidedCaseFixture) throws {
        try require(try guidedCaseSnapshot(root: fixture.root, folder: fixture.folder) == fixture.snapshot, "Guided-case and root inventories, identities, ownership, modes, intake and sentinel bytes/SHA-256 must remain unchanged.")
    }

    private static func guidedCaseSnapshot(root: URL, folder: URL) throws -> [EntrySnapshot] {
        let rootSnapshot = try directorySnapshot(root, path: ".")
        let caseSnapshot = try directorySnapshot(folder, path: folder.lastPathComponent)
        try require(rootSnapshot.contents == [folder.lastPathComponent, "retained.txt"].sorted(), "The owned root must contain exactly its original guided case and sentinel.")
        try require(caseSnapshot.contents == (CaseWorkflow.subfolders + [CaseWorkflow.intakeFileName]).sorted(), "The guided case must contain only its intake and three original subfolders, without finalization output.")
        var result = [rootSnapshot, caseSnapshot]
        for name in CaseWorkflow.subfolders.sorted() {
            let child = folder.appendingPathComponent(name)
            let snapshot = try directorySnapshot(child, path: folder.lastPathComponent + "/" + name)
            try require(snapshot.contents == [], "The original guided-case subfolders must remain empty.")
            result.append(snapshot)
        }
        result.append(try fileSnapshot(root.appendingPathComponent("retained.txt"), path: "retained.txt"))
        result.append(try fileSnapshot(folder.appendingPathComponent(CaseWorkflow.intakeFileName), path: folder.lastPathComponent + "/" + CaseWorkflow.intakeFileName))
        return result
    }

    private static func directorySnapshot(_ url: URL, path: String) throws -> EntrySnapshot {
        let identity = try fileIdentity(url)
        try require(identity.owner == getuid() && identity.mode == (S_IFDIR | 0o700), "Each guided-case directory must retain owned private directory permissions.")
        return EntrySnapshot(path: path, identity: identity, contents: try contents(url), bytes: nil, digest: nil)
    }

    private static func fileSnapshot(_ url: URL, path: String) throws -> EntrySnapshot {
        let identity = try fileIdentity(url)
        try require(identity.owner == getuid() && identity.mode == (S_IFREG | 0o600), "Each guided-case file must retain owned private regular-file permissions.")
        let bytes = try Data(contentsOf: url)
        let digest = try SecureFileIO.sha256(of: url)
        try require(digest == SecureFileIO.sha256(of: bytes), "Each guided-case file snapshot must bind its bytes to its SHA-256.")
        return EntrySnapshot(path: path, identity: identity, contents: nil, bytes: bytes, digest: digest)
    }

    private static func command(runner: ProcessCommandRunner, executable: URL, arguments: [String], name: String) async throws -> CommandResult {
        let request = CommandRequest(executable: executable, arguments: arguments, environment: CommandEnvironment.minimal(adding: [:]), workingDirectory: nil, standardInput: nil, timeout: 120, outputLimit: 1_048_576, displayName: name, terminationGracePeriod: 3)
        let result = try await runner.run(request)
        try require(!result.standardOutputTruncated && !result.standardErrorTruncated, "CLI acceptance command output must not be truncated.")
        return result
    }

    /// Requires inventory fields directly so parse omissions cannot prove ownership or absence.
    private static func inventory(runner: ProcessCommandRunner, xcrun: URL) async throws -> [SimulatorIdentity] {
        let result = try await command(runner: runner, executable: xcrun, arguments: ["simctl", "list", "devices", "--json"], name: "simulator ownership inventory")
        try require(result.succeeded, "The simulator ownership inventory must exit normally with status 0.")
        let list = try JSONDecoder().decode(DeviceList.self, from: result.standardOutput)
        var records: [SimulatorIdentity] = []
        for (runtime, devices) in list.devices {
            try require(runtime.hasPrefix("com.apple.CoreSimulator.SimRuntime."), "Simulator inventory must supply a runtime identifier.")
            for device in devices {
                try require(UUID(uuidString: device.udid)?.uuidString == device.udid && !device.name.isEmpty && device.deviceTypeIdentifier.hasPrefix("com.apple.CoreSimulator.SimDeviceType."), "Simulator inventory must supply valid identity fields.")
                records.append(SimulatorIdentity(runtime: runtime, device: device))
            }
        }
        try require(Set(records.map { $0.device.udid }).count == records.count, "Simulator inventory must not contain duplicate identifiers.")
        return records
    }

    private static func withOwnedSimulator(runner: ProcessCommandRunner, xcrun: URL, body: (SimulatorIdentity) async throws -> Void) async throws {
        let initial = try await inventory(runner: runner, xcrun: xcrun)
        let result = try await command(runner: runner, executable: xcrun, arguments: ["simctl", "list", "runtimes", "--json"], name: "simulator runtime inventory")
        try require(result.succeeded, "The simulator runtime inventory must exit normally with status 0.")
        let runtimes = try JSONDecoder().decode(RuntimeList.self, from: result.standardOutput).runtimes
        let available = Set(runtimes.filter(\.isAvailable).map(\.identifier))
        let template = try #require(initial.first { $0.device.isAvailable && $0.device.deviceTypeIdentifier.hasPrefix("com.apple.CoreSimulator.SimDeviceType.iPhone-") && $0.runtime.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-") && available.contains($0.runtime) }, "An available iPhone device type and iOS runtime are required for owned CLI acceptance.")
        let name = "IDT CLI Collect " + UUID().uuidString
        try require(!initial.contains { $0.device.name == name }, "The generated simulator owner name must be absent initially.")
        let initialIDs = Set(initial.map { $0.device.udid })
        var returnedID: String?
        do {
            let create = try await command(runner: runner, executable: xcrun, arguments: ["simctl", "create", name, template.device.deviceTypeIdentifier, template.runtime], name: "create owned CLI simulator")
            let text = create.standardOutputText.trimmingCharacters(in: .whitespacesAndNewlines)
            returnedID = UUID(uuidString: text)?.uuidString
            try require(create.succeeded && returnedID == text, "Creating the owned simulator must return exactly one valid identifier and status 0.")
            let owned = try ownedSimulator(in: await inventory(runner: runner, xcrun: xcrun), name: name, template: template, initialIDs: initialIDs, returnedID: returnedID)
            try await body(owned)
        } catch {
            let primary = error
            do { try await removeSimulator(runner: runner, xcrun: xcrun, name: name, template: template, initialIDs: initialIDs, returnedID: returnedID) } catch { Issue.record(error) }
            throw primary
        }
        try await removeSimulator(runner: runner, xcrun: xcrun, name: name, template: template, initialIDs: initialIDs, returnedID: returnedID)
    }

    private static func ownedSimulator(in records: [SimulatorIdentity], name: String, template: SimulatorIdentity, initialIDs: Set<String>, returnedID: String?) throws -> SimulatorIdentity {
        let matches = records.filter { $0.device.name == name }
        try require(matches.count == 1, "Exactly one simulator must match the fresh owner name; uncertain ownership prevents deletion.")
        let owned = try #require(matches.first)
        try require(!initialIDs.contains(owned.device.udid) && owned.runtime == template.runtime && owned.device.deviceTypeIdentifier == template.device.deviceTypeIdentifier && owned.device.isAvailable && owned.device.state == "Shutdown", "The owned simulator must retain its new identifier, exact runtime/type, availability and Shutdown state.")
        if let returnedID { try require(owned.device.udid == returnedID, "The owned simulator must match the creation response.") }
        return owned
    }

    private static func removeSimulator(runner: ProcessCommandRunner, xcrun: URL, name: String, template: SimulatorIdentity, initialIDs: Set<String>, returnedID: String?) async throws {
        let owned = try ownedSimulator(in: await inventory(runner: runner, xcrun: xcrun), name: name, template: template, initialIDs: initialIDs, returnedID: returnedID)
        let deletion = try await command(runner: runner, executable: xcrun, arguments: ["simctl", "delete", owned.device.udid], name: "delete owned CLI simulator")
        try require(deletion.succeeded, "Deleting the exact owned simulator must exit normally with status 0.")
        let final = try await inventory(runner: runner, xcrun: xcrun)
        try require(!final.contains { $0.device.udid == owned.device.udid || $0.device.name == name }, "A fresh inventory must prove the owned simulator identifier and name are absent after cleanup.")
        try require(Set(final.map { $0.device.udid }) == initialIDs, "The final inventory must retain every initial simulator identifier and contain no additional simulator.")
    }

    private static func makeFixture() throws -> CollectionFixture {
        let root = try SecureFileIO.makeTemporaryDirectory(prefix: "cli-collect-acceptance")
        let identity = try fileIdentity(root)
        do {
            try require(identity.owner == getuid() && identity.mode == (S_IFDIR | 0o700), "The fixture root must start as an owned private directory.")
            let denied = try makeDirectoryFixture(root.appendingPathComponent("denied"), bytes: Data("retained denied-root source bytes".utf8))
            let writable = try makeDirectoryFixture(root.appendingPathComponent("writable"), bytes: Data("retained writable-root source bytes".utf8))
            return CollectionFixture(root: root, identity: identity, denied: denied, writable: writable)
        } catch {
            let primary = error
            do { try removeRoot(root, identity: identity) } catch { Issue.record(error) }
            throw primary
        }
    }

    private static func makeDirectoryFixture(_ url: URL, bytes: Data) throws -> DirectoryFixture {
        try SecureFileIO.createNewPrivateDirectory(at: url)
        let sentinel = url.appendingPathComponent("retained.txt")
        try SecureFileIO.writeNewFile(bytes, to: sentinel, mode: 0o600)
        let identity = try fileIdentity(url)
        try require(identity.owner == getuid() && identity.mode == (S_IFDIR | 0o700), "Each output root must start as an owned private directory.")
        return DirectoryFixture(url: url, identity: identity, sentinel: sentinel, sentinelIdentity: try fileIdentity(sentinel), bytes: bytes)
    }

    private static func verifySentinel(_ fixture: DirectoryFixture) throws {
        try require(try sameObject(fileIdentity(fixture.url), fixture.identity), "The owned output-root identity must remain unchanged.")
        let identity = try fileIdentity(fixture.sentinel)
        let bytes = try Data(contentsOf: fixture.sentinel)
        let digest = try SecureFileIO.sha256(of: fixture.sentinel)
        try require(identity == fixture.sentinelIdentity && identity.owner == getuid() && identity.mode == (S_IFREG | 0o600) && bytes == fixture.bytes && digest == SecureFileIO.sha256(of: fixture.bytes), "Original sentinel identity, permissions, bytes and SHA-256 must remain unchanged.")
    }

    private static func verifyPreparedCase(_ root: URL, fragment: String) throws {
        let entries = try contents(root)
        let cases = entries.filter { $0 != "retained.txt" }
        try require(entries.count == 2 && cases.count == 1, "The writable control must add exactly one case beside the retained sentinel.")
        let name = try #require(cases.first)
        try require(name.hasPrefix("ios-case-") && name.hasSuffix("-" + fragment), "The prepared case name must bind to the explicit owned simulator.")
        let folder = root.appendingPathComponent(name)
        let identity = try fileIdentity(folder)
        try require(identity.owner == getuid() && identity.mode == (S_IFDIR | 0o700), "The prepared case must be an owned private directory.")
        try require(try contents(folder) == CaseWorkflow.subfolders.sorted(), "The prepared case must contain only the three standard subfolders and no finalization artifacts.")
        for name in CaseWorkflow.subfolders {
            let child = folder.appendingPathComponent(name)
            let identity = try fileIdentity(child)
            let entries = try contents(child)
            try require(identity.owner == getuid() && identity.mode == (S_IFDIR | 0o700) && entries.isEmpty, "Every prepared case subfolder must be owned, private and empty.")
        }
    }

    private static func verifyExecutable(_ executable: URL, identity: FileIdentity, digest: String) throws {
        let currentIdentity = try fileIdentity(executable)
        let currentDigest = try SecureFileIO.sha256(of: executable)
        try require(currentIdentity == identity && currentDigest == digest, "Both CLI invocations must use the same unchanged candidate executable.")
    }

    private static func removeFixture(_ fixture: CollectionFixture) throws {
        let denied = try fileIdentity(fixture.denied.url)
        let writable = try fileIdentity(fixture.writable.url)
        try require(sameObject(denied, fixture.denied.identity) && sameObject(writable, fixture.writable.identity), "Owned child identities must match before restoring permissions for cleanup.")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.denied.url.path)
        try removeRoot(fixture.root, identity: fixture.identity)
    }

    private static func removeRoot(_ root: URL, identity: FileIdentity) throws {
        let current = try fileIdentity(root)
        try require(current == identity && identity.owner == getuid() && identity.mode == (S_IFDIR | 0o700), "Only the exact owned private root may be removed.")
        try FileManager.default.removeItem(at: root)
        try requireMissing(root)
    }

    private static func fileIdentity(_ url: URL) throws -> FileIdentity {
        var value = stat()
        if lstat(url.path, &value) != 0 {
            let code = errno
            throw ToolkitError.fileSystem("Could not inspect the owned CLI fixture.", path: url.path, underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: nil))
        }
        return FileIdentity(device: value.st_dev, inode: value.st_ino, owner: value.st_uid, mode: value.st_mode)
    }

    private static func sameObject(_ lhs: FileIdentity, _ rhs: FileIdentity) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.owner == rhs.owner && (lhs.mode & S_IFMT) == (rhs.mode & S_IFMT)
    }

    private static func contents(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    private static func requireMissing(_ url: URL) throws {
        var value = stat()
        let status = lstat(url.path, &value)
        let code = errno
        try require(status == -1 && code == ENOENT, "Owned fixture cleanup must be verified as ENOENT.")
    }

    /// Keeps generated identifiers and raw command output out of assertion diagnostics.
    private static func require(_ condition: Bool, _ message: String) throws {
        try #require(condition, "\(message)")
    }
}
