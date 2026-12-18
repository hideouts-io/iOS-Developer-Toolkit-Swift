import Foundation
import Testing
@testable import DeviceKit
import DeviceTestSupport
import ToolkitCore

@Suite("Device discovery")
struct DiscoveryTests {
    let coreDevice = CoreDeviceClient.parseDevices(Fixture.json("coredevice/list-devices.json"))

    @Test func mergesUSBMuxAndCoreDeviceByUDID() {
        let mux = USBMuxDevice(deviceID: 4, udid: "00008110001234560ABC801E", connectionType: "USB")
        let devices = DeviceMerger.merge(usbmux: [mux], enrichment: [:], coreDevice: coreDevice, simulators: [])
        let phone = try! #require(devices.first { $0.udid == "00008110-001234560ABC801E" })
        #expect(phone.usbmuxDeviceID == 4)
        #expect(phone.sources == [.usbmux, .coreDevice])
        #expect(phone.name == "Test iPhone")
        #expect(phone.supportsLockdownServices && phone.supportsCoreDevice)
        #expect(devices.filter { $0.udid == "00008110-001234560ABC801E" }.count == 1)
    }

    @Test func usbmuxOnlyDevicesUseLockdownEnrichment() {
        let mux = USBMuxDevice(deviceID: 9, udid: "00008030000000000000002E", connectionType: "USB")
        let enrichment = LockdownEnrichment(name: "Lab iPhone", productType: "iPhone14,5", productVersion: "17.5", buildVersion: "21F79", pairingState: .paired, developerMode: .disabled)
        let devices = DeviceMerger.merge(usbmux: [mux], enrichment: [DeviceMerger.key(mux.udid): enrichment], coreDevice: [], simulators: [])
        #expect(devices.count == 1)
        #expect(devices[0].name == "Lab iPhone")
        #expect(devices[0].marketingName == "iPhone 13")
        #expect(devices[0].developerMode == .disabled)
        #expect(devices[0].sources == [.usbmux])
        #expect(!devices[0].supportsCoreDevice)
    }

    @Test func unpairedLockdownOverridesUnknownPairing() {
        let mux = USBMuxDevice(deviceID: 9, udid: "00008030000000000000002E", connectionType: "USB")
        let devices = DeviceMerger.merge(usbmux: [mux], enrichment: [DeviceMerger.key(mux.udid): LockdownEnrichment(pairingState: .unpaired)], coreDevice: [], simulators: [])
        #expect(devices[0].pairingState == .unpaired)
    }

    @Test func offlineCoreDeviceEntriesAreHidden() {
        var offline = coreDevice[0]
        offline.transportType = nil
        let devices = DeviceMerger.merge(usbmux: [], enrichment: [:], coreDevice: [offline], simulators: [])
        #expect(devices.isEmpty)
    }

    @Test func multipleDevicesStaySeparateAndSimulatorsFollowPhysical() {
        let muxA = USBMuxDevice(deviceID: 1, udid: "00008110001234560ABC801E", connectionType: "USB")
        let muxB = USBMuxDevice(deviceID: 2, udid: "00008030000000000000002E", connectionType: "USB")
        let muxBWifi = USBMuxDevice(deviceID: 3, udid: "00008030000000000000002E", connectionType: "Network")
        let simulator = SimulatorRecord(udid: "SIM-1", name: "iPhone 17 Pro", state: .booted, isAvailable: true, availabilityError: nil, deviceTypeIdentifier: nil, runtime: nil, runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-3", dataPath: nil, logPath: nil, deviceTypeName: nil)
        let unavailable = SimulatorRecord(udid: "SIM-2", name: "Old", state: .shutdown, isAvailable: false, availabilityError: "runtime missing", deviceTypeIdentifier: nil, runtime: nil, runtimeIdentifier: "x", dataPath: nil, logPath: nil, deviceTypeName: nil)
        let devices = DeviceMerger.merge(usbmux: [muxA, muxB, muxBWifi], enrichment: [:], coreDevice: [], simulators: [simulator, unavailable])
        #expect(devices.count == 3)
        #expect(devices.last?.kind == .simulator)
        let second = try! #require(devices.first { $0.udid == "00008030-000000000000002E" })
        #expect(second.transports == [.usb, .network])
        #expect(second.usbmuxDeviceID == 2)
        #expect(Set(devices.map(\.id)).count == 3)
    }

    @Test func coordinatorPublishesAttachedDeviceWithLockdownDetails() async throws {
        let server = try FakeDeviceServer()
        server.listenSendsDetach = false
        server.domainValues["com.apple.security.mac.amfi"] = ["DeveloperModeStatus": true]
        try await server.start()
        defer { Task { await server.stop() } }
        let discovery = DeviceDiscovery(configuration: .init(usbmux: server.client, coreDevice: nil, simulators: nil))
        await discovery.start()
        var found: Device?
        for await snapshot in await discovery.updates() {
            if let device = snapshot.physicalDevices.first, device.pairingState == .paired {
                found = device
                break
            }
        }
        await discovery.stop()
        let device = try #require(found)
        #expect(device.name == "Test iPhone")
        #expect(device.marketingName == "iPhone 15 Pro")
        #expect(device.developerMode == .enabled)
        #expect(device.osVersion == "18.2")
        #expect(device.architecture == "arm64e")
    }

    @Test func coordinatorReportsMissingDaemon() async throws {
        let discovery = DeviceDiscovery(configuration: .init(usbmux: USBMuxClient(socketPath: "/tmp/nope-\(UUID().uuidString)"), coreDevice: nil, simulators: nil))
        await discovery.start()
        var status: SourceStatus = .notChecked
        for await snapshot in await discovery.updates() where snapshot.usbmux != .notChecked {
            status = snapshot.usbmux
            break
        }
        await discovery.stop()
        #expect(!status.isAvailable)
        #expect(status.summary.contains("usbmuxd"))
    }
}

@Suite("Discovery enrichment ownership")
struct DiscoveryOwnershipTests {
    @Test func obsoleteCompletionPreservesPendingOwner() async throws {
        try await withControlledDiscovery(name: "Older attachment") { fixture in
            let first = try await fixture.result(1)
            #expect(first.name == "Older attachment" && first.pairingState == .paired)
            let older = try await fixture.enrichmentTask()
            fixture.server.lockdownValues["DeviceName"] = "Newer attachment"
            await fixture.discovery.refreshAll()
            let second = try await fixture.result(2)
            #expect(second.name == "Newer attachment" && second.pairingState == .paired)
            let newer = try await fixture.enrichmentTask()

            try #require(await fixture.results.release(1))
            await older.value
            #expect(await fixture.discovery.pendingEnrichmentTasks.count == 1)
            #expect(await fixture.discovery.current.physicalDevices.first?.name != "Older attachment")
            try #require(await fixture.results.release(2))
            await newer.value
            #expect(await fixture.discovery.current.physicalDevices.first?.name == "Newer attachment")
            #expect(await fixture.discovery.pendingEnrichmentTasks.isEmpty)
        }
    }

    @Test func lateActualResultCannotOverwriteNewerFacts() async throws {
        try await withControlledDiscovery(name: "Obsolete result") { fixture in
            _ = try await fixture.result(1)
            let older = try await fixture.enrichmentTask()
            fixture.server.lockdownValues["DeviceName"] = "Current result"
            await fixture.discovery.refreshAll()
            let current = try await fixture.result(2)
            #expect(current.name == "Current result" && current.pairingState == .paired)
            let newer = try await fixture.enrichmentTask()
            try #require(await fixture.results.release(2))
            await newer.value
            #expect(await fixture.discovery.current.physicalDevices.first?.name == "Current result")

            try #require(await fixture.results.release(1))
            await older.value
            #expect(await fixture.discovery.current.physicalDevices.first?.name == "Current result")
            #expect(await fixture.discovery.current.physicalDevices.first?.pairingState == .paired)
            #expect(await fixture.discovery.pendingEnrichmentTasks.isEmpty)
        }
    }

    @Test func detachedAttachmentCannotRestoreTrustAfterReattachment() async throws {
        try await withControlledDiscovery(name: "Initial attachment") { fixture in
            _ = try await fixture.result(1)
            let initial = try await fixture.enrichmentTask()
            try #require(await fixture.results.release(1))
            await initial.value
            #expect(await fixture.discovery.current.physicalDevices.first?.pairingState == .paired)

            fixture.server.lockdownValues["DeviceName"] = "Detached attachment"
            await fixture.discovery.refreshAll()
            _ = try await fixture.result(2)
            let detached = try await fixture.enrichmentTask()
            try await fixture.server.sendDiscoveryEvent(.detached(deviceID: fixture.server.deviceID))
            _ = try await fixture.snapshot { $0.physicalDevices.isEmpty }
            fixture.server.lockdownValues["DeviceName"] = "Reattached current device"
            let attachment = USBMuxDevice(deviceID: fixture.server.deviceID, udid: fixture.server.serial, connectionType: "USB", productID: nil, locationID: nil)
            try await fixture.server.sendDiscoveryEvent(.attached(attachment))
            let current = try await fixture.result(3)
            #expect(current.name == "Reattached current device" && current.pairingState == .paired)
            let reattached = try await fixture.enrichmentTask()
            #expect(await fixture.discovery.current.physicalDevices.first?.pairingState == .unknown)
            try #require(await fixture.results.release(3))
            await reattached.value
            try #require(await fixture.results.release(2))
            await detached.value
            #expect(await fixture.discovery.current.physicalDevices.first?.name == "Reattached current device")
            #expect(await fixture.discovery.current.physicalDevices.first?.pairingState == .paired)
        }
    }

    @Test func normalizedRemainingTransportRetainsTrust() async throws {
        try await withControlledDiscovery(name: "Trusted device") { fixture in
            _ = try await fixture.result(1)
            let initial = try await fixture.enrichmentTask()
            try #require(await fixture.results.release(1))
            await initial.value
            let network = USBMuxDevice(deviceID: fixture.server.deviceID + 1, udid: fixture.server.udid.lowercased(), connectionType: "Network", productID: nil, locationID: nil)
            try await fixture.server.sendDiscoveryEvent(.attached(network))
            _ = try await fixture.snapshot { $0.physicalDevices.first?.transports == [.usb, .network] }
            try await fixture.server.sendDiscoveryEvent(.detached(deviceID: fixture.server.deviceID))
            let remaining = try await fixture.snapshot { $0.physicalDevices.first?.transports == [.network] }
            #expect(remaining.physicalDevices.first?.name == "Trusted device")
            #expect(remaining.physicalDevices.first?.pairingState == .paired)
            #expect(await fixture.results.count == 1)
            #expect(await fixture.discovery.pendingEnrichmentTasks.isEmpty)
        }
    }

    @Test func alreadyCancelledRefreshPreservesCurrentFacts() async throws {
        try await withControlledDiscovery(name: "Current trusted device") { fixture in
            _ = try await fixture.result(1)
            let initial = try await fixture.enrichmentTask()
            try #require(await fixture.results.release(1))
            await initial.value
            await fixture.results.releaseAllAndFuture()
            let entry = DiscoveryEntryPermit()
            let refresh = Task {
                await entry.hold()
                #expect(Task.isCancelled)
                await fixture.discovery.refreshAll()
            }
            do {
                try await withTimeout(5, operation: "Waiting for controlled refresh entry") { try await entry.waitForEntry() }
                refresh.cancel()
                await entry.release()
                await refresh.value
            } catch {
                refresh.cancel()
                await entry.release()
                await refresh.value
                throw error
            }
            await fixture.finishEnrichments()
            #expect(await fixture.discovery.current.physicalDevices.first?.name == "Current trusted device")
            #expect(await fixture.discovery.current.physicalDevices.first?.pairingState == .paired)
            #expect(await fixture.results.count == 1)
        }
    }
}

private struct ControlledDiscovery: Sendable {
    let server: FakeDeviceServer
    let results: DiscoveryResultGate
    let discovery: DeviceDiscovery

    func result(_ index: Int) async throws -> LockdownEnrichment {
        let results = results
        return try await withTimeout(5, operation: "Waiting for an actual discovery client result") { try await results.arrival(index) }
    }

    func enrichmentTask() async throws -> Task<Void, Never> {
        let tasks = await discovery.pendingEnrichmentTasks
        #expect(tasks.count == 1)
        let task = try #require(tasks.first)
        await results.track(task)
        return task
    }

    func snapshot(matching predicate: @escaping @Sendable (DiscoverySnapshot) -> Bool) async throws -> DiscoverySnapshot {
        let discovery = discovery
        return try await withTimeout(5, operation: "Waiting for a controlled discovery event") {
            for await snapshot in await discovery.updates() where predicate(snapshot) { return snapshot }
            throw ToolkitError.cancelled("Waiting for a controlled discovery event")
        }
    }

    func finishEnrichments() async {
        await results.releaseAllAndFuture()
        for task in await discovery.pendingEnrichmentTasks { await results.track(task) }
        await results.finishTrackedTasks()
    }

    func close() async {
        await finishEnrichments()
        await discovery.stop()
        await server.stop()
        #expect(!server.hasDiscoveryListener)
        #expect(!FileManager.default.fileExists(atPath: server.directory.path))
    }
}

private func withControlledDiscovery(name: String, body: @Sendable (ControlledDiscovery) async throws -> Void) async throws {
    let server = try FakeDeviceServer()
    server.listenSendsDetach = false
    server.lockdownValues["DeviceName"] = .string(name)
    server.domainValues["com.apple.security.mac.amfi"] = ["DeveloperModeStatus": true]
    let results = DiscoveryResultGate()
    let configuration = DeviceDiscovery.Configuration(usbmux: server.client, coreDevice: nil, simulators: nil, enrichWithLockdown: true, coreDeviceInterval: 30, fallbackSimulatorInterval: 120)
    let discovery = DeviceDiscovery(configuration: configuration, enrichDevice: { device, usbmux in
        let actual = await DeviceDiscovery.enrich(device, usbmux: usbmux)
        return await results.hold(actual)
    }, listUSBMuxDevices: { try await $0.listDevices() })
    let fixture = ControlledDiscovery(server: server, results: results, discovery: discovery)
    do {
        try await server.start()
        await discovery.start()
        try await withTimeout(5, operation: "Waiting for controlled Listen readiness") {
            while !server.hasDiscoveryListener {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        try await body(fixture)
        await fixture.close()
    } catch {
        await fixture.close()
        throw error
    }
}

/// Holds results only after real protocol work and DeviceSession cleanup have completed.
/// Held result delivery deliberately ignores cancellation, while arrival waits are cancellable.
private actor DiscoveryResultGate {
    private var results: [LockdownEnrichment] = []
    private var held: [Int: CheckedContinuation<LockdownEnrichment, Never>] = [:]
    private var arrivals: [UUID: (index: Int, continuation: CheckedContinuation<LockdownEnrichment, Error>)] = [:]
    private var trackedTasks: [Task<Void, Never>] = []
    private var released = false

    var count: Int { results.count }

    func hold(_ actual: LockdownEnrichment) async -> LockdownEnrichment {
        results.append(actual)
        let index = results.count
        return await withCheckedContinuation { continuation in
            if released { continuation.resume(returning: actual) }
            else { held[index] = continuation }
            let waiting = arrivals.filter { $0.value.index == index }
            for (identifier, waiter) in waiting {
                arrivals[identifier] = nil
                waiter.continuation.resume(returning: actual)
            }
        }
    }

    func arrival(_ index: Int) async throws -> LockdownEnrichment {
        if results.indices.contains(index - 1) { return results[index - 1] }
        if released { throw CancellationError() }
        let identifier = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { arrivals[identifier] = (index, continuation) }
            }
        } onCancel: {
            Task { await self.cancelArrival(identifier) }
        }
    }

    private func cancelArrival(_ identifier: UUID) {
        arrivals.removeValue(forKey: identifier)?.continuation.resume(throwing: CancellationError())
    }

    func release(_ index: Int) -> Bool {
        guard let continuation = held.removeValue(forKey: index) else { return false }
        continuation.resume(returning: results[index - 1])
        return true
    }

    func releaseAllAndFuture() {
        released = true
        let pending = held
        held.removeAll()
        for (index, continuation) in pending { continuation.resume(returning: results[index - 1]) }
        let waiting = Array(arrivals.values)
        arrivals.removeAll()
        for waiter in waiting { waiter.continuation.resume(throwing: CancellationError()) }
    }

    func track(_ task: Task<Void, Never>) { trackedTasks.append(task) }

    func finishTrackedTasks() async {
        let tasks = trackedTasks
        trackedTasks.removeAll()
        for task in tasks { await task.value }
    }
}

private actor DiscoveryEntryPermit {
    private let entries: AsyncStream<Void>
    private let entryContinuation: AsyncStream<Void>.Continuation
    private var held: CheckedContinuation<Void, Never>?
    private var released = false

    init() {
        (entries, entryContinuation) = AsyncStream<Void>.makeStream()
    }

    func hold() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            held = continuation
            entryContinuation.yield(())
        }
    }

    func waitForEntry() async throws {
        for await _ in entries { return }
        throw CancellationError()
    }

    func release() {
        released = true
        held?.resume()
        held = nil
        entryContinuation.finish()
    }
}
