import DeviceKit
import Darwin
import Foundation
import Testing
import ToolkitCore
@testable import ToolkitFeatures

@Suite("Case folder creation errors")
struct CaseWorkflowTests {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func target() -> DeviceTarget {
        DeviceTarget(kind: .demo, udid: "SYNTHETIC-CASE-CREATION", name: "Synthetic case input", osVersion: nil, usbmuxDeviceID: nil, coreDeviceIdentifier: nil, transport: .local)
    }

    @Test func permissionDenialPreservesTheFilesystemErrorAndExistingBytes() throws {
        try withOwnedRoot { root in
            let target = target()
            let folder = root.appendingPathComponent(CaseWorkflow.folderName(for: target, at: date))
            let sentinel = root.appendingPathComponent("retained.txt")
            let bytes = Data("existing source bytes remain unchanged".utf8)
            try SecureFileIO.writeNewFile(bytes, to: sentinel)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)

            let status = mkdir(folder.path, 0o700)
            let code = errno
            try #require(status == -1, "The owned read-only root must reject the real mkdir call.")
            #expect(code == EACCES)

            var filesystemFailure: ToolkitError?
            do {
                try SecureFileIO.createNewPrivateDirectory(at: folder)
            } catch let error as ToolkitError {
                filesystemFailure = error
            }
            let expected = try #require(filesystemFailure, "The real filesystem must deny creation in the owned read-only root.")
            #expect(expected.kind == .fileSystem)
            #expect(expected.technicalDetail?.contains(NSPOSIXErrorDomain) == true)

            let actual = try creationFailure(in: root, target: target, at: date)
            #expect(actual == expected)
            #expect(actual.technicalDetail?.contains(folder.path) == true)
            #expect(try Data(contentsOf: sentinel) == bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["retained.txt"])
            #expect(!FileManager.default.fileExists(atPath: folder.path))
            let permissions = try #require(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber)
            #expect(permissions.intValue == 0o500)
        }
    }

    @Test func caseCollisionPreservesTheExistingCaseAndItsBytes() throws {
        try withOwnedRoot { root in
            let target = target()
            let folder = try CaseWorkflow.createCaseFolder(in: root, target: target, at: date)
            let sentinel = folder.appendingPathComponent("snapshots/retained.txt")
            let bytes = Data("existing case bytes remain unchanged".utf8)
            try SecureFileIO.writeNewFile(bytes, to: sentinel)
            let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            let identity = try #require(try FileManager.default.attributesOfItem(atPath: folder.path)[.systemFileNumber] as? NSNumber)

            let error = try creationFailure(in: root, target: target, at: date)

            #expect(error.kind == .fileSystem)
            #expect(error.message.contains("already exists"))
            #expect(error.technicalDetail?.contains(folder.path) == true)
            #expect(try Data(contentsOf: sentinel) == bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == entries)
            #expect(SecureFileIO.regularFiles(under: folder).map(\.relativePath) == ["snapshots/retained.txt"])
            let retainedIdentity = try #require(try FileManager.default.attributesOfItem(atPath: folder.path)[.systemFileNumber] as? NSNumber)
            #expect(retainedIdentity.uint64Value == identity.uint64Value)
        }
    }

    private func creationFailure(in root: URL, target: DeviceTarget, at date: Date) throws -> ToolkitError {
        var failure: ToolkitError?
        do {
            _ = try CaseWorkflow.createCaseFolder(in: root, target: target, at: date)
        } catch let error as ToolkitError {
            failure = error
        }
        return try #require(failure, "Case creation must fail without changing the owned fixture.")
    }

    private func withOwnedRoot(_ body: (URL) throws -> Void) throws {
        let root = try SecureFileIO.makeTemporaryDirectory(prefix: "case-creation-errors")
        defer {
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                try FileManager.default.removeItem(at: root)
                #expect(!FileManager.default.fileExists(atPath: root.path))
            } catch {
                Issue.record(error)
            }
        }
        try body(root)
    }
}
