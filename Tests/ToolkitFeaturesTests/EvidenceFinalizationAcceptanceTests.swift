#if DEBUG
import Darwin
import Foundation
import Testing
import ToolkitCore
@testable import ToolkitFeatures

@Suite("Owned native evidence finalization fixtures", .serialized)
struct EvidenceFinalizationAcceptanceTests {
    private func makeRoot(in parent: URL, owner: UUID) throws -> URL {
        let root = parent.appendingPathComponent("idt-evidence-native-" + owner.uuidString.lowercased(), isDirectory: true)
        try SecureFileIO.createNewPrivateDirectory(at: root)
        return root
    }

    private func remove(_ folder: URL) {
        do { try FileManager.default.removeItem(at: folder) }
        catch { Issue.record("Owned native acceptance test cleanup failed: \(error)") }
    }

    private func restore(_ folder: URL) {
        do { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        catch { Issue.record("Owned native acceptance test permission restoration failed: \(error)") }
    }

    @Test(arguments: EvidenceFinalizationAcceptance.Scenario.allCases)
    func finalizesOwnedInputsOrRetainsTheActualWriteFailure(scenario: EvidenceFinalizationAcceptance.Scenario) throws {
        let parent = try SecureFileIO.makeTemporaryDirectory(prefix: "native-evidence-fixture")
        defer { remove(parent) }
        let owner = UUID()
        let root = try makeRoot(in: parent, owner: owner)
        let fixture = try EvidenceFinalizationAcceptance.prepare(in: root, owner: owner, scenario: scenario)
        let snapshots = fixture.caseFolder.appendingPathComponent("snapshots", isDirectory: true)
        defer { if scenario == .metadataUnwritable { restore(snapshots) } }
        let raw = snapshots.appendingPathComponent("raw.txt")
        let original = try Data(contentsOf: raw)
        #expect(original == Data("owned native acceptance bytes; no acquisition\n".utf8))

        if scenario == .metadataUnwritable {
            do {
                _ = try EvidenceFinalizationAcceptance.finalize(fixture)
                Issue.record("The real metadata write-denial fixture was reported as finalized.")
            } catch let error as ToolkitError {
                #expect(error.kind == .fileSystem)
                #expect(error.message.contains("snapshots/device-record.json"))
                #expect(error.recovery?.contains(fixture.caseFolder.path) == true)
                #expect(error.technicalDetail?.contains("Cause:") == true)
            }
            #expect(!FileManager.default.fileExists(atPath: fixture.caseFolder.appendingPathComponent("manifest.json").path))
            #expect(!FileManager.default.fileExists(atPath: fixture.caseFolder.appendingPathComponent("SHA256SUMS").path))
        } else {
            let result = try EvidenceFinalizationAcceptance.finalize(fixture)
            let stored = try JSONOutput.decoder().decode(CollectionManifest.self, from: Data(contentsOf: fixture.caseFolder.appendingPathComponent("manifest.json")))
            #expect(stored.outcome == result.outcome)
            #expect(stored.stoppedEarly == (scenario == .stoppedEarly))
            #expect(try HashManifest.verify(folder: fixture.caseFolder, fileName: "SHA256SUMS").isEmpty)
        }
        #expect(try Data(contentsOf: raw) == original)
        let receipt = Data("owned native acceptance receipt\n".utf8)
        try EvidenceFinalizationAcceptance.writeReceipt(receipt, for: fixture)
        #expect(try Data(contentsOf: root.appendingPathComponent("app-receipt.json")) == receipt)
        let permissions = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("app-receipt.json").path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
    }

    @Test func refusesWrongOwnerNameWithoutCreatingACase() throws {
        let parent = try SecureFileIO.makeTemporaryDirectory(prefix: "native-evidence-owner")
        defer { remove(parent) }
        let root = try makeRoot(in: parent, owner: UUID())
        #expect(throws: ToolkitError.self) { _ = try EvidenceFinalizationAcceptance.prepare(in: root, owner: UUID(), scenario: .complete) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func refusesARootSymlinkWithoutChangingItsTarget() throws {
        let parent = try SecureFileIO.makeTemporaryDirectory(prefix: "native-evidence-link")
        defer { remove(parent) }
        let target = parent.appendingPathComponent("retained-target", isDirectory: true)
        try SecureFileIO.createNewPrivateDirectory(at: target)
        let sentinel = Data("existing target must survive".utf8)
        let original = target.appendingPathComponent("sentinel.txt")
        try SecureFileIO.writeNewFile(sentinel, to: original, mode: 0o600)
        let owner = UUID()
        let link = parent.appendingPathComponent("idt-evidence-native-" + owner.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        #expect(throws: ToolkitError.self) { _ = try EvidenceFinalizationAcceptance.prepare(in: link, owner: owner, scenario: .complete) }
        #expect(try Data(contentsOf: original) == sentinel)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == ["sentinel.txt"])
    }

    @Test func refusesNonemptyAndReusedRootsWithoutReplacingBytes() throws {
        let parent = try SecureFileIO.makeTemporaryDirectory(prefix: "native-evidence-reuse")
        defer { remove(parent) }
        let owner = UUID()
        let root = try makeRoot(in: parent, owner: owner)
        let fixture = try EvidenceFinalizationAcceptance.prepare(in: root, owner: owner, scenario: .complete)
        _ = try EvidenceFinalizationAcceptance.finalize(fixture)
        let manifestURL = fixture.caseFolder.appendingPathComponent("manifest.json")
        let original = try Data(contentsOf: manifestURL)
        #expect(throws: ToolkitError.self) { _ = try EvidenceFinalizationAcceptance.prepare(in: root, owner: owner, scenario: .complete) }
        #expect(try Data(contentsOf: manifestURL) == original)
        #expect(try HashManifest.verify(folder: fixture.caseFolder, fileName: "SHA256SUMS").isEmpty)
    }

    @Test func refusesAReplacedRootBeforeFinalization() throws {
        let parent = try SecureFileIO.makeTemporaryDirectory(prefix: "native-evidence-replacement")
        defer { remove(parent) }
        let owner = UUID()
        let root = try makeRoot(in: parent, owner: owner)
        let fixture = try EvidenceFinalizationAcceptance.prepare(in: root, owner: owner, scenario: .complete)
        let retained = parent.appendingPathComponent("retained-root", isDirectory: true)
        try FileManager.default.moveItem(at: root, to: retained)
        try SecureFileIO.createNewPrivateDirectory(at: root)
        let sentinel = Data("replacement root must survive".utf8)
        let sentinelURL = root.appendingPathComponent("sentinel.txt")
        try SecureFileIO.writeNewFile(sentinel, to: sentinelURL, mode: 0o600)
        #expect(throws: ToolkitError.self) { _ = try EvidenceFinalizationAcceptance.finalize(fixture) }
        #expect(throws: ToolkitError.self) { try EvidenceFinalizationAcceptance.writeReceipt(Data("must not publish".utf8), for: fixture) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("app-receipt.json").path))
        #expect(try Data(contentsOf: sentinelURL) == sentinel)
        let retainedCase = retained.appendingPathComponent(fixture.caseFolder.lastPathComponent, isDirectory: true)
        #expect(try Data(contentsOf: retainedCase.appendingPathComponent("snapshots/raw.txt")) == Data("owned native acceptance bytes; no acquisition\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: retainedCase.appendingPathComponent("manifest.json").path))
    }

    @Test(arguments: [mode_t(0o755), mode_t(0o750), mode_t(0o500)])
    func refusesUnexpectedRootPermissions(mode: mode_t) throws {
        let parent = try SecureFileIO.makeTemporaryDirectory(prefix: "native-evidence-permissions")
        defer { remove(parent) }
        let owner = UUID()
        let root = try makeRoot(in: parent, owner: owner)
        defer { restore(root) }
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: root.path)
        #expect(throws: ToolkitError.self) { _ = try EvidenceFinalizationAcceptance.prepare(in: root, owner: owner, scenario: .complete) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
#endif
