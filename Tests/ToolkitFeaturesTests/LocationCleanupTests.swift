import DeviceKit
import Testing
@testable import ToolkitFeatures

@Suite("Location cleanup ownership")
struct LocationCleanupTests {
    private func target(kind: DeviceKind, selector: String, name: String, osVersion: String, transport: DeviceTransport) -> DeviceTarget {
        DeviceTarget(kind: kind, udid: selector, name: name, osVersion: osVersion, usbmuxDeviceID: nil, coreDeviceIdentifier: nil, transport: transport)
    }

    @Test func capturesEachTargetWithoutChangingEarlierOwnership() {
        let physical = target(kind: .physical, selector: "CLEANUP-A", name: "Physical fixture", osVersion: "26.6", transport: .usb)
        let simulator = target(kind: .simulator, selector: "CLEANUP-A", name: "Simulator fixture", osVersion: "26.6", transport: .local)
        let empty = LocationCleanup(targets: [])
        let first = empty.capturing(physical)
        let both = first.capturing(simulator)

        #expect(empty.targets.isEmpty)
        #expect(first.targets == [LocationCleanupTarget(target: physical, clearFailure: nil)])
        #expect(both.targets.count == 2)
        #expect(both.capturedTarget(for: physical)?.target == physical)
        #expect(both.capturedTarget(for: simulator)?.target == simulator)
        #expect(both.capturedTarget(for: physical)?.id != both.capturedTarget(for: simulator)?.id)
    }

    @Test func refreshedMetadataKeepsOneOwnerAndItsClearFailure() {
        let original = target(kind: .physical, selector: "CLEANUP-A", name: "Original fixture", osVersion: "26.5", transport: .usb)
        let refreshed = DeviceTarget(kind: .physical, udid: "CLEANUP-A", name: "Renamed fixture", osVersion: "26.6", usbmuxDeviceID: 7, coreDeviceIdentifier: "UPDATED-CORE-ID", transport: .network)
        let failed = LocationCleanup(targets: []).capturing(original).recordingClearFailure(on: original, message: "Clear did not complete.")
        let updated = failed.capturing(refreshed)

        #expect(original != refreshed)
        #expect(updated.targets.count == 1)
        #expect(updated.capturedTarget(for: original)?.target == refreshed)
        #expect(updated.capturedTarget(for: refreshed)?.clearFailure == "Clear did not complete.")
        #expect(failed.capturedTarget(for: original)?.target == original)
        #expect(failed.capturedTarget(for: original)?.clearFailure == "Clear did not complete.")
    }

    @Test func failedClearRetainsResponsibilityUntilSuccessfulClear() {
        let first = target(kind: .simulator, selector: "CLEANUP-A", name: "First fixture", osVersion: "26.6", transport: .local)
        let second = target(kind: .simulator, selector: "CLEANUP-B", name: "Second fixture", osVersion: "26.6", transport: .local)
        let owned = LocationCleanup(targets: []).capturing(first).capturing(second)
        let failed = owned.recordingClearFailure(on: first, message: "Target unavailable; retry Clear when connected.")
        let cleared = failed.clearing(first)

        #expect(failed.targets.count == 2)
        #expect(failed.capturedTarget(for: first)?.target == first)
        #expect(failed.capturedTarget(for: first)?.clearFailure == "Target unavailable; retry Clear when connected.")
        #expect(failed.capturedTarget(for: second)?.clearFailure == nil)
        #expect(cleared.capturedTarget(for: first) == nil)
        #expect(cleared.targets == [LocationCleanupTarget(target: second, clearFailure: nil)])
        #expect(owned.capturedTarget(for: first)?.clearFailure == nil)
        #expect(failed.capturedTarget(for: first) != nil)
    }

    @Test func unrelatedTargetCannotRemoveOrAcquireCleanupResponsibility() {
        let captured = target(kind: .simulator, selector: "CLEANUP-A", name: "Captured fixture", osVersion: "26.6", transport: .local)
        let unrelated = target(kind: .simulator, selector: "CLEANUP-C", name: "Unrelated fixture", osVersion: "26.6", transport: .local)
        let owned = LocationCleanup(targets: []).capturing(captured)

        #expect(owned.capturedTarget(for: unrelated) == nil)
        #expect(owned.clearing(unrelated) == owned)
        #expect(owned.recordingClearFailure(on: unrelated, message: "No owned cleanup.") == owned)
    }
}
