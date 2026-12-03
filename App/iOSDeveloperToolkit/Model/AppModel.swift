import DeviceKit
import Foundation
import Observation
import OSLog
import SwiftUI
import ToolkitCore
import ToolkitFeatures

#if DEBUG
enum EvidenceAcceptancePhase: String {
    case unavailable, ready, running, recorded, failed
}

private struct EvidenceNativeRequest: Sendable {
    let owner: UUID
    let root: URL
    let scenario: EvidenceFinalizationAcceptance.Scenario

    init(arguments: [String], environment: [String: String]) throws {
        for name in ["-ui-testing", "-demo-mode", "-evidence-native-acceptance"] {
            let indices = arguments.indices.filter { arguments[$0] == name }
            guard indices.count == 1, let index = indices.first,
                  arguments.indices.contains(index + 1), arguments[index + 1] == "YES" else {
                throw ToolkitError.invalidInput("Evidence acceptance requires exactly one explicit \(name) YES argument.")
            }
        }
        guard environment["GITHUB_ACTIONS"] == "true", environment["IDT_EVIDENCE_NATIVE_ACCEPTANCE"] == "1" else {
            throw ToolkitError.invalidInput("Evidence acceptance is available only to the opted-in hosted Debug UI test.")
        }
        guard let ownerText = environment["IDT_EVIDENCE_OWNER"], let owner = UUID(uuidString: ownerText),
              ownerText == owner.uuidString.lowercased(),
              let rootPath = environment["IDT_EVIDENCE_ROOT"], rootPath.hasPrefix("/"),
              !rootPath.contains("\0"), !rootPath.contains("\n"), !rootPath.contains("\r"),
              let scenarioText = environment["IDT_EVIDENCE_SCENARIO"],
              let scenario = EvidenceFinalizationAcceptance.Scenario(rawValue: scenarioText) else {
            throw ToolkitError.invalidInput("Evidence acceptance requires a canonical owner UUID, absolute owned root, and declared scenario.")
        }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard root.path == root.standardizedFileURL.path,
              root.lastPathComponent == "idt-evidence-native-" + ownerText else {
            throw ToolkitError.invalidInput("The evidence acceptance root must be the fresh directory named for its owner UUID.")
        }
        self.owner = owner
        self.root = root
        self.scenario = scenario
    }
}

private struct EvidenceNativeReceipt: Encodable {
    let owner: String
    let scenario: String
    let caseRelativePath: String
    let recordID: String
    let recordOutcome: String
    let returnedManifestOutcome: String?
    let returnedManifestStoppedEarly: Bool?
    let presentedErrorMessage: String?
    let statusMessage: String?
}

private func waitForEvidenceAcceptanceRecord(
    stream: AsyncStream<[OperationRecord]>, title: String, outputPath: String
) async throws -> OperationRecord {
    try await withThrowingTaskGroup(of: OperationRecord.self) { group in
        group.addTask {
            for await records in stream {
                try Task.checkCancellation()
                if let record = records.first(where: { $0.title == title && $0.outputPaths == [outputPath] }) {
                    return record
                }
            }
            throw ToolkitError(.cancelled, message: "Evidence acceptance stopped before its journal record arrived.")
        }
        group.addTask {
            try await Task.sleep(for: .seconds(10))
            throw ToolkitError(.timedOut, message: "The evidence acceptance operation did not publish its journal record within 10 seconds.")
        }
        defer { group.cancelAll() }
        guard let record = try await group.next() else {
            throw ToolkitError(.internalInconsistency, message: "The evidence acceptance journal observer returned no result.")
        }
        return record
    }
}
#endif

/// A finalized case can still have failed identification or incomplete coverage.
private func evidenceJournalCompletion(_ manifest: CollectionManifest) -> (outcome: OperationOutcome, error: String?) {
    if manifest.outcome == .failed {
        return (.failed, "Required device identification did not succeed. Review the finalized manifest before using the retained files.")
    }
    if manifest.stoppedEarly {
        return (.cancelled, "Collection was stopped early. The retained case was finalized with incomplete coverage.")
    }
    if manifest.outcome == .partial {
        let failed = manifest.steps.filter { $0.status == .failed }.count
        let unavailable = manifest.steps.filter { $0.status == .unavailable }.count
        let cancelled = manifest.steps.filter { $0.status == .cancelled }.count
        return (.failed, "The case was finalized with coverage gaps: \(failed) failed, \(unavailable) unavailable and \(cancelled) cancelled steps. Review its manifest before relying on the evidence.")
    }
    return (.succeeded, nil)
}

/// An error ready for an alert: plain message first, technical details on request.
struct PresentedError: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
    let recovery: String?
    let details: String?

    init(_ error: Error, context: String? = nil) {
        if let toolkitError = error as? ToolkitError {
            title = toolkitError.title
            message = toolkitError.message
            recovery = toolkitError.recovery
            details = toolkitError.technicalDetail
        } else {
            title = context ?? "Something Went Wrong"
            message = error.localizedDescription
            recovery = nil
            details = String(describing: error)
        }
    }
}

/// A long-running operation shown in the toolbar activity list, with a Stop control.
@Observable
@MainActor
final class RunningOperation: Identifiable {
    let id = UUID()
    let title: String
    let targetLabel: String?
    let startedAt = Date()
    var progress: Double?
    var status: String = ""
    fileprivate var cancelAction: (() -> Void)?

    init(title: String, targetLabel: String?) {
        self.title = title
        self.targetLabel = targetLabel
    }

    func cancel() {
        cancelAction?()
        status = "Stopping…"
    }

    /// Updates progress from any context.
    nonisolated func report(_ status: String, progress: Double? = nil) {
        Task { @MainActor in
            self.status = status
            if let progress { self.progress = progress }
        }
    }
}

@Observable
@MainActor
final class AppModel {
    // MARK: Services

    let runner: OwnedCommandRunning = ProcessCommandRunner()
    let journal = OperationJournal()
    let discovery: DeviceDiscovery
    /// A fresh executor carries the current developer-image folders.
    var executor: ActionExecutor { ActionExecutor(runner: runner, developerImageFolders: developerImage.folders) }
    let logger = ToolkitLog.application

    // MARK: State

    var snapshot = DiscoverySnapshot()
    var selectedDeviceID: String? {
        didSet { UserDefaults.standard.set(selectedDeviceID, forKey: "selectedDeviceID") }
    }
    var workspace: Workspace = .overview
    /// The Actions page's category filter and selection (set by profiles and the command palette).
    var actionsCategory = "All"
    var selectedActionID: String?
    /// Resets presentation filters after explicit navigation, even when saved values are unchanged.
    var actionsNavigationID = UUID()
    var demoMode: Bool {
        didSet {
            UserDefaults.standard.set(demoMode, forKey: "demoMode")
            if demoMode { selectedDeviceID = DemoMode.device.id }
        }
    }
    var journalRecords: [OperationRecord] = []
    var operations: [RunningOperation] = []
    var presentedError: PresentedError?
    var developerTools: DeveloperToolsStatus?
    var readinessResults: [String: [CapabilityResult]] = [:]
    var toolchainReport = ""
    var isCommandPalettePresented = false
    var isDeveloperModeGuidePresented = false
    var isReconnectGuidePresented = false
    var isShortcutReferencePresented = false
    var isAdvancedModePresented = false
    /// The Advanced Mode command line (kept between openings; Tool Reference can fill it in).
    var advancedModeText = "device info details"
    var isRefreshing = false
    var statusMessage: String?

    // Feature models
    let developerImage: DeveloperImageModel
    let firmware: FirmwareModel
    let location: LocationModel
    let logs: LiveLogsModel
    let apps: AppsModel
    let backup: BackupModel
    let evidence: EvidenceModel
    let security: SecurityAnalysisModel
    let install: InstallModel
    let externalTools: ExternalToolsModel

    private var discoveryTask: Task<Void, Never>?
    private var journalTask: Task<Void, Never>?

#if DEBUG
    private var evidenceNativeRequested = false
    private var evidenceNativeRequest: EvidenceNativeRequest?
    private var evidenceNativeFixture: EvidenceFinalizationAcceptance.Fixture?
    private var evidenceNativeStartupError: PresentedError?
    var evidenceAcceptancePhase: EvidenceAcceptancePhase = .unavailable
    var evidenceAcceptanceAvailable: Bool { evidenceNativeRequested }
#endif

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        // Launch flags are `-flag YES|NO` pairs (AppKit parses arguments as key/value pairs).
        func flag(_ name: String) -> Bool? {
            guard let index = arguments.firstIndex(of: name) else { return nil }
            let value = arguments.indices.contains(index + 1) ? arguments[index + 1].uppercased() : "YES"
            return !(value == "NO" || value == "0" || value == "FALSE")
        }
        let uiTesting = flag("-ui-testing") ?? false
        let forceDemo = flag("-demo-mode") ?? false
        demoMode = forceDemo || (!uiTesting && UserDefaults.standard.bool(forKey: "demoMode"))
        selectedDeviceID = forceDemo ? DemoMode.device.id : UserDefaults.standard.string(forKey: "selectedDeviceID")
        // UI tests run without touching real discovery sources.
        let configuration: DeviceDiscovery.Configuration = uiTesting
            ? .init(usbmux: USBMuxClient(socketPath: "/nonexistent/ui-testing-usbmuxd"), coreDevice: nil, simulators: nil, enrichWithLockdown: false)
            : .init()
        discovery = DeviceDiscovery(configuration: configuration)
        developerImage = DeveloperImageModel()
        firmware = FirmwareModel()
        location = LocationModel()
        logs = LiveLogsModel()
        apps = AppsModel()
        backup = BackupModel()
        evidence = EvidenceModel()
        security = SecurityAnalysisModel()
        install = InstallModel()
        externalTools = ExternalToolsModel()
        if let destination = arguments.firstIndex(of: "-workspace").flatMap({ arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }).flatMap(Workspace.init(rawValue:)) {
            workspace = destination
        }
#if DEBUG
        if arguments.contains("-evidence-native-acceptance") {
            evidenceNativeRequested = true
            do {
                let request = try EvidenceNativeRequest(arguments: arguments, environment: ProcessInfo.processInfo.environment)
                evidenceNativeFixture = try EvidenceFinalizationAcceptance.prepare(in: request.root, owner: request.owner, scenario: request.scenario)
                evidenceNativeRequest = request
                evidenceAcceptancePhase = .ready
                workspace = .activity
            } catch {
                evidenceNativeStartupError = PresentedError(error)
                evidenceAcceptancePhase = .failed
            }
        }
#endif
    }

    // MARK: Lifecycle

    func start() {
#if DEBUG
        if evidenceNativeRequested {
            startJournalObservation()
            if let error = evidenceNativeStartupError { presentedError = error }
            return
        }
#endif
        guard discoveryTask == nil else { return }
        logger.info("Application started")
        let discovery = self.discovery
        discoveryTask = Task { [weak self] in
            await discovery.start()
            for await snapshot in await discovery.updates() {
                self?.apply(snapshot)
            }
        }
        startJournalObservation()
        Task { [weak self] in
            guard let self else { return }
            self.developerTools = await DeveloperToolsStatus.probe(runner: self.runner)
        }
    }

    func stop() {
        discoveryTask?.cancel()
        journalTask?.cancel()
#if DEBUG
        if evidenceNativeRequested { return }
#endif
        let discovery = self.discovery
        Task { await discovery.stop() }
        logs.stopAll()
        location.stopPlayback()
        security.cancel()
    }

    private func startJournalObservation() {
        guard journalTask == nil else { return }
        let journal = self.journal
        journalTask = Task { [weak self] in
            for await records in await journal.updates() {
                self?.journalRecords = records
            }
        }
    }

#if DEBUG
    /// Exercises the real operation and journal consumers without starting discovery.
    func runEvidenceFinalizationAcceptance() async {
        guard evidenceAcceptancePhase == .ready,
              let request = evidenceNativeRequest, let fixture = evidenceNativeFixture else {
            evidenceAcceptancePhase = .failed
            present(ToolkitError.invalidInput("Evidence acceptance requires one fresh, validated hosted test fixture."))
            return
        }
        evidenceAcceptancePhase = .running
        do {
            let title = "Evidence acceptance \(request.owner.uuidString.lowercased())"
            let stream = await journal.updates()
            let result = await run(title, workspace: .evidence, target: nil,
                                   transport: "Local evidence finalization acceptance",
                                   argv: [], outputPaths: [fixture.caseFolder.path], presentErrors: true,
                                   onStart: nil) { _ in
                try EvidenceFinalizationAcceptance.finalize(fixture)
            }
            let operationError = presentedError?.message
            let operationStatus = statusMessage
            let record = try await waitForEvidenceAcceptanceRecord(stream: stream, title: title, outputPath: fixture.caseFolder.path)
            let prefix = request.root.path + "/"
            guard fixture.caseFolder.path.hasPrefix(prefix) else {
                throw ToolkitError.fileSystem("The acceptance case escaped its owned root.", path: fixture.caseFolder.path)
            }
            let receipt = EvidenceNativeReceipt(
                owner: request.owner.uuidString.lowercased(), scenario: request.scenario.rawValue,
                caseRelativePath: String(fixture.caseFolder.path.dropFirst(prefix.count)),
                recordID: record.id, recordOutcome: record.outcome.rawValue,
                returnedManifestOutcome: result?.outcome.rawValue,
                returnedManifestStoppedEarly: result?.stoppedEarly,
                presentedErrorMessage: operationError, statusMessage: operationStatus
            )
            try EvidenceFinalizationAcceptance.writeReceipt(try JSONOutput.encode(receipt), for: fixture)
            evidenceAcceptancePhase = .recorded
        } catch {
            evidenceAcceptancePhase = .failed
            present(error)
        }
    }
#endif

    private func apply(_ snapshot: DiscoverySnapshot) {
        let previous = Set(self.snapshot.devices.map(\.id))
        self.snapshot = snapshot
        let current = Set(snapshot.devices.map(\.id))
        if let selectedDeviceID, !demoMode || selectedDeviceID != DemoMode.device.id, !current.contains(selectedDeviceID), previous.contains(selectedDeviceID) {
            statusMessage = "The selected device disconnected."
        }
        if selectedDeviceID == nil || (selectedDevice == nil && !previous.contains(selectedDeviceID ?? "")) {
            // Choose a sensible default: the first connected physical device, else nothing.
            if let firstPhysical = snapshot.physicalDevices.first { selectedDeviceID = firstPhysical.id }
        }
    }

    func refreshDevices() async {
        isRefreshing = true
        await discovery.refreshAll()
        isRefreshing = false
    }

    // MARK: Devices

    var allDevices: [Device] {
        demoMode ? [DemoMode.device] + snapshot.devices : snapshot.devices
    }

    var physicalDevices: [Device] { allDevices.filter { $0.kind == .physical || $0.kind == .demo } }
    var simulatorDevices: [Device] { allDevices.filter { $0.kind == .simulator } }

    var selectedDevice: Device? {
        guard let selectedDeviceID else { return nil }
        return allDevices.first { $0.id == selectedDeviceID }
    }

    var selectedTarget: DeviceTarget? { selectedDevice?.target }

    func readiness(for device: Device?) -> [CapabilityResult] {
        guard let device else { return [] }
        return readinessResults[device.id] ?? CapabilityRow.rows(for: device.kind).map(\.untested)
    }

    // MARK: Operations

    /// Runs `body` as a tracked, cancellable operation. Errors are presented to the user (never
    /// silently dropped) and a journal record is written either way.
    @discardableResult
    func run<T: Sendable>(
        _ title: String,
        workspace: Workspace,
        target: DeviceTarget?,
        transport: String,
        argv: [String] = [],
        outputPaths: [String] = [],
        presentErrors: Bool = true,
        onStart: ((RunningOperation) -> Void)? = nil,
        _ body: @escaping @Sendable (RunningOperation) async throws -> T
    ) async -> T? {
        let operation = RunningOperation(title: title, targetLabel: target?.shortLabel)
        operations.append(operation)
        onStart?(operation)
        let started = Date()
        let work = Task<T, Error> { try await body(operation) }
        operation.cancelAction = { work.cancel() }
        let result: Result<T, Error> = await withTaskCancellationHandler {
            do {
                return .success(try await work.value)
            } catch {
                return .failure(error)
            }
        } onCancel: {
            work.cancel()
        }
        operations.removeAll { $0.id == operation.id }

        let finished = Date()
        switch result {
        case .success(let value):
            let completion: (outcome: OperationOutcome, error: String?) = (value as? CollectionManifest).map(evidenceJournalCompletion) ?? (.succeeded, nil)
            record(title: title, workspace: workspace, target: target, transport: transport, argv: argv, started: started, finished: finished, outcome: completion.outcome, error: completion.error, outputPaths: outputPaths)
            if let failure = completion.error {
                if completion.outcome == .cancelled { statusMessage = failure }
                else if presentErrors { present(ToolkitError(.commandFailed, message: failure, recovery: "Review the retained case and its manifest for details.")) }
            }
            return value
        case .failure(let error):
            let outcome = OperationOutcome.from(error)
            record(title: title, workspace: workspace, target: target, transport: transport, argv: argv, started: started, finished: finished, outcome: outcome, error: (error as? ToolkitError)?.message ?? error.localizedDescription, outputPaths: outputPaths)
            logger.error("\(title, privacy: .private) failed: \(outcome.rawValue, privacy: .public)")
            if presentErrors && outcome != .cancelled {
                presentedError = PresentedError(error, context: title)
            } else if outcome == .cancelled {
                statusMessage = "\(title) was stopped."
            }
            return nil
        }
    }

    func record(title: String, workspace: Workspace, target: DeviceTarget?, transport: String, argv: [String], started: Date, finished: Date, outcome: OperationOutcome, error: String?, outputPaths: [String]) {
        let record = OperationRecord(title: title, workspace: workspace.title, target: target?.shortLabel ?? "This Mac", transport: transport, argv: argv, startedAt: started, finishedAt: finished, outcome: outcome, errorMessage: error, outputPaths: outputPaths)
        let journal = self.journal
        Task { await journal.append(record) }
    }

    /// Opens Advanced Mode, optionally with a command line filled in (never run automatically).
    func openAdvancedMode(command: String? = nil) {
        if let command { advancedModeText = command }
        isAdvancedModePresented = true
    }

    /// Shows one action on the Actions page, widening the category filter if it hides the action.
    func openAction(_ id: String) {
        guard let action = ActionCatalog.descriptor(id) else { return }
        if actionsCategory != "All" && actionsCategory != action.category { actionsCategory = "All" }
        selectedActionID = id
        workspace = .actions
        actionsNavigationID = UUID()
    }

    func present(_ error: Error) {
        presentedError = PresentedError(error)
    }

    // MARK: Readiness

    func runReadiness(for device: Device) async {
        let probe = CapabilityProbe(runner: runner, developerImageFolders: developerImage.folders)
        readinessResults[device.id] = CapabilityRow.rows(for: device.kind).map(\.untested)
        let results = await run("Readiness Check", workspace: .readiness, target: device.target, transport: "Native services + CoreDevice", presentErrors: false) { _ in
            await probe.run(for: device)
        }
        guard let results else { return }
        readinessResults[device.id] = results
        if device.kind == .physical {
            try? CompatibilityStore().append(CompatibilityObservation(device: device, results: results))
        }
    }

    func runToolchainCheck() async {
        let runner = self.runner
        if let results = await run("Toolchain check", workspace: .help, target: nil, transport: "xcrun help", { _ in await ToolchainCheck.run(runner: runner) }) {
            toolchainReport = ToolchainCheck.render(results)
        }
    }
}
