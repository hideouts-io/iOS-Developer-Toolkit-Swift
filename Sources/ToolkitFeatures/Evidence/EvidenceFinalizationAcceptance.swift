#if DEBUG
import Darwin
import DeviceKit
import Foundation
import ToolkitCore

/// Owned filesystem inputs for native finalization acceptance, without device acquisition.
/// The App separately guards activation of its hosted UI acceptance mode.
public enum EvidenceFinalizationAcceptance {
    public enum Scenario: String, CaseIterable, Sendable {
        case complete
        case partial
        case failed
        case stoppedEarly
        case metadataUnwritable
    }

    public struct Fixture: Sendable {
        public let caseFolder: URL
        public let manifest: CollectionManifest
        fileprivate let root: URL
        fileprivate let owner: UUID
        fileprivate let device: Device
        fileprivate let rootIdentity: DirectoryIdentity
        fileprivate let caseIdentity: DirectoryIdentity
        fileprivate let snapshotsIdentity: DirectoryIdentity
        fileprivate let snapshotsMode: mode_t
    }

    fileprivate struct DirectoryIdentity: Sendable, Equatable {
        let volume: dev_t
        let inode: ino_t
    }

    /// Requires a caller-created, empty, owner-only root bound to this launch's UUID.
    /// Failed preparation/finalization retains only the caller's owned fixture for inspection.
    public static func prepare(in root: URL, owner: UUID, scenario: Scenario) throws -> Fixture {
        let rootIdentity = try validatedRoot(root, owner: owner)
        guard try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw ToolkitError.fileSystem("Native evidence acceptance requires a fresh empty root.", path: root.path)
        }
        let device = Device(kind: .physical, udid: "SYNTHETIC-NATIVE-EVIDENCE", name: "Synthetic native acceptance input")
        let date = Date()
        let folder = try CaseWorkflow.createCaseFolder(in: root, target: device.target, at: date)
        let snapshots = folder.appendingPathComponent("snapshots", isDirectory: true)
        try SecureFileIO.writeNewFile(Data("owned native acceptance bytes; no acquisition\n".utf8), to: snapshots.appendingPathComponent("raw.txt"), mode: 0o600)
        let snapshotsMode: mode_t = scenario == .metadataUnwritable ? 0o500 : 0o700
        if scenario == .metadataUnwritable {
            guard chmod(snapshots.path, snapshotsMode) == 0 else {
                throw fileError("Could not prepare the owned metadata write-denial fixture.", at: snapshots)
            }
        }
        guard try validatedRoot(root, owner: owner) == rootIdentity else {
            throw ToolkitError.fileSystem("The native evidence acceptance root changed during preparation.", path: root.path)
        }
        let options = CollectionOptions(durationSeconds: 0, includeClassicSyslog: false, includeUnifiedLogs: false, includePacketCapture: false, includeScreenshot: false, includeCrashReports: false, includeOSLogArchive: false, includeDVTLogging: false)
        let manifest = CollectionManifest(applicationVersion: ToolkitVersion.current, targetUDID: device.udid, targetName: device.name, targetModel: nil, targetOSVersion: nil, targetBuild: nil, options: options, startedAt: date, finishedAt: date, outcome: outcome(for: scenario), stoppedEarly: scenario == .stoppedEarly, steps: steps(for: scenario, at: date))
        return Fixture(caseFolder: folder, manifest: manifest, root: root, owner: owner, device: device, rootIdentity: rootIdentity, caseIdentity: try directoryIdentity(at: folder, mode: 0o700), snapshotsIdentity: try directoryIdentity(at: snapshots, mode: snapshotsMode), snapshotsMode: snapshotsMode)
    }

    /// Calls the ordinary throwing finalizer; no result or error is substituted.
    public static func finalize(_ fixture: Fixture) throws -> CollectionManifest {
        try validateOwnership(fixture)
        try EvidenceCollector.finalize(manifest: fixture.manifest, device: fixture.device, caseFolder: fixture.caseFolder)
        return fixture.manifest
    }

    /// Rechecks ownership after journal observation before publishing the fixed receipt.
    public static func writeReceipt(_ data: Data, for fixture: Fixture) throws {
        try validateOwnership(fixture)
        try SecureFileIO.writeNewFile(data, to: fixture.root.appendingPathComponent("app-receipt.json"), mode: 0o600)
    }

    private static func validateOwnership(_ fixture: Fixture) throws {
        guard try validatedRoot(fixture.root, owner: fixture.owner) == fixture.rootIdentity,
              try directoryIdentity(at: fixture.caseFolder, mode: 0o700) == fixture.caseIdentity,
              try directoryIdentity(at: fixture.caseFolder.appendingPathComponent("snapshots", isDirectory: true), mode: fixture.snapshotsMode) == fixture.snapshotsIdentity else {
            throw ToolkitError.fileSystem("The owned native evidence fixture no longer matches its recorded directory identity.", path: fixture.root.path)
        }
    }

    private static func validatedRoot(_ root: URL, owner: UUID) throws -> DirectoryIdentity {
        guard root.isFileURL, root.path.hasPrefix("/"), root.standardizedFileURL.path == root.path,
              root.lastPathComponent == "idt-evidence-native-" + owner.uuidString.lowercased() else {
            throw ToolkitError.invalidInput("The native evidence acceptance root must belong to this launch's owner UUID.")
        }
        return try directoryIdentity(at: root, mode: 0o700)
    }

    private static func directoryIdentity(at url: URL, mode: mode_t) throws -> DirectoryIdentity {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            throw fileError("Could not inspect the owned native evidence acceptance folder.", at: url)
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_uid == getuid(), metadata.st_mode & 0o7777 == mode else {
            throw ToolkitError.fileSystem("Native evidence acceptance requires a real folder owned by this user with its expected private permissions.", path: url.path)
        }
        return DirectoryIdentity(volume: metadata.st_dev, inode: metadata.st_ino)
    }

    private static func fileError(_ message: String, at url: URL) -> ToolkitError {
        let code = errno
        return ToolkitError.fileSystem(message, path: url.path, underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: nil))
    }

    private static func outcome(for scenario: Scenario) -> CollectionOutcome {
        switch scenario {
        case .complete, .metadataUnwritable: return .complete
        case .partial, .stoppedEarly: return .partial
        case .failed: return .failed
        }
    }

    private static func steps(for scenario: Scenario, at date: Date) -> [CollectionStep] {
        let identification = CollectionStep(id: "synthetic-identification", title: "Synthetic identification input", mechanism: "No acquisition performed", required: true, status: scenario == .failed ? .failed : .succeeded, attempts: 1, startedAt: date, finishedAt: date, outputPath: nil, detail: "Native finalization acceptance input only.")
        switch scenario {
        case .complete, .failed, .metadataUnwritable:
            return [identification]
        case .partial:
            return [identification, CollectionStep(id: "synthetic-unavailable", title: "Synthetic unavailable coverage", mechanism: "No acquisition performed", required: false, status: .unavailable, attempts: 1, startedAt: date, finishedAt: date, outputPath: nil, detail: "Native finalization acceptance input only.")]
        case .stoppedEarly:
            return [identification, CollectionStep(id: "synthetic-stopped", title: "Synthetic stopped coverage", mechanism: "No acquisition performed", required: false, status: .cancelled, attempts: 1, startedAt: date, finishedAt: date, outputPath: nil, detail: "Native finalization acceptance input only.")]
        }
    }
}
#endif
