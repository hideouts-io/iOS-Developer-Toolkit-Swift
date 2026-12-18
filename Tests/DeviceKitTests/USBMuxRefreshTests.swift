import Foundation
import Testing
@testable import DeviceKit
import DeviceTestSupport
import ToolkitCore

@Suite("USBMux list refresh ownership")
struct USBMuxRefreshTests {
    @Test func newerSuccessSurvivesOlderSuccess() async throws {
        try await withRefreshFixture(configuration: listOnlyConfiguration) { fixture in
            try await fixture.server.start()
            fixture.server.setListedDevices([])
            let older = await fixture.beginRefresh()
            #expect(try await fixture.success(1).isEmpty)
            fixture.server.setListedDevices([fixture.device])
            let newer = await fixture.beginRefresh()
            #expect(try await fixture.success(2).count == 1)
            try await fixture.releaseList(2)
            await newer.value
            let current = await fixture.discovery.current
            #expect(current.physicalDevices.count == 1)
            #expect(current.usbmux == .available(count: 1))

            try await fixture.releaseList(1)
            await older.value
            #expect(await fixture.discovery.current == current)
        }
    }

    @Test func newerSuccessSurvivesOlderConnectionFailure() async throws {
        try await withRefreshFixture(configuration: listOnlyConfiguration) { fixture in
            let older = await fixture.beginRefresh()
            _ = try await fixture.failure(1)
            try await fixture.server.start()
            let newer = await fixture.beginRefresh()
            #expect(try await fixture.success(2).count == 1)
            try await fixture.releaseList(2)
            await newer.value
            let current = await fixture.discovery.current
            #expect(current.usbmux == .available(count: 1))

            try await fixture.releaseList(1)
            await older.value
            #expect(await fixture.discovery.current == current)
        }
    }

    @Test func cancelledCurrentSuccessPreservesSnapshotWithoutFollowup() async throws {
        try await withRefreshFixture(configuration: listOnlyConfiguration) { fixture in
            try await fixture.server.start()
            let initial = await fixture.discovery.current
            #expect(initial.coreDevice == .notChecked)
            let refresh = await fixture.beginRefresh()
            #expect(try await fixture.success(1).count == 1)
            refresh.cancel()
            try await fixture.releaseList(1)
            await refresh.value
            #expect(refresh.isCancelled)
            #expect(await fixture.discovery.current == initial)
        }
    }

    @Test func cancelledCurrentFailurePreservesAcceptedSnapshot() async throws {
        try await withRefreshFixture(configuration: listOnlyConfiguration) { fixture in
            try await fixture.server.start()
            let seed = await fixture.beginRefresh()
            _ = try await fixture.success(1)
            try await fixture.releaseList(1)
            await seed.value
            let accepted = await fixture.discovery.current
            await fixture.server.stop()
            let refresh = await fixture.beginRefresh()
            _ = try await fixture.failure(2)
            refresh.cancel()
            try await fixture.releaseList(2)
            await refresh.value
            #expect(refresh.isCancelled)
            #expect(await fixture.discovery.current == accepted)
        }
    }

    @Test func currentConnectionFailurePublishesUnavailable() async throws {
        try await withRefreshFixture(configuration: listOnlyConfiguration) { fixture in
            let refresh = await fixture.beginRefresh()
            let actual = try await fixture.failure(1)
            try await fixture.releaseList(1)
            await refresh.value
            let current = await fixture.discovery.current
            #expect(current.usbmux == .unavailable(reason: actual.message))
            #expect(current.physicalDevices.isEmpty)
            #expect(current.coreDevice == .unavailable(reason: "Not configured"))
        }
    }

    @Test func cancelledLatestRequestDoesNotRestoreOlderResult() async throws {
        try await withRefreshFixture(configuration: listOnlyConfiguration) { fixture in
            try await fixture.server.start()
            let seed = await fixture.beginRefresh()
            _ = try await fixture.success(1)
            try await fixture.releaseList(1)
            await seed.value
            let accepted = await fixture.discovery.current
            fixture.server.setListedDevices([])
            let older = await fixture.beginRefresh()
            #expect(try await fixture.success(2).isEmpty)
            let latest = await fixture.beginRefresh()
            #expect(try await fixture.success(3).isEmpty)
            latest.cancel()
            try await fixture.releaseList(3)
            await latest.value
            try await fixture.releaseList(2)
            await older.value
            #expect(await fixture.discovery.current == accepted)
        }
    }

    @Test func stopInvalidatesPendingExplicitRefresh() async throws {
        try await withRefreshFixture(configuration: listOnlyConfiguration) { fixture in
            try await fixture.server.start()
            let seed = await fixture.beginRefresh()
            _ = try await fixture.success(1)
            try await fixture.releaseList(1)
            await seed.value
            fixture.server.setListedDevices([])
            let refresh = await fixture.beginRefresh()
            #expect(try await fixture.success(2).isEmpty)
            await fixture.discovery.stop()
            let stopped = await fixture.discovery.current
            try await fixture.releaseList(2)
            await refresh.value
            #expect(!refresh.isCancelled)
            #expect(await fixture.discovery.current == stopped)
        }
    }

    @Test func obsoleteRefreshCannotCancelNewerEnrichment() async throws {
        try await withRefreshFixture(configuration: enrichedConfiguration) { fixture in
            try await fixture.server.start()
            await fixture.discovery.start()
            _ = try await fixture.success(1)
            try await fixture.releaseList(1)
            try await withTimeout(5, operation: "Waiting for the controlled discovery listener") {
                while !fixture.server.hasDiscoveryListener {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
            let seedResult = try await fixture.enrichment(1)
            #expect(seedResult.pairingState == .paired)
            let seed = try await fixture.captureEnrichment()
            try await fixture.releaseEnrichment(1)
            await seed.value

            let older = await fixture.beginRefresh()
            _ = try await fixture.success(2)
            let newer = await fixture.beginRefresh()
            _ = try await fixture.success(3)
            try await fixture.releaseList(3)
            await newer.value
            let currentResult = try await fixture.enrichment(2)
            #expect(currentResult.pairingState == .paired)
            let current = try await fixture.captureEnrichment()
            #expect(!current.isCancelled)

            try await fixture.releaseList(2)
            await older.value
            #expect(!current.isCancelled)
            try await fixture.releaseEnrichment(2)
            await current.value
        }
    }
}

private typealias ActualUSBMuxList = Result<[USBMuxDevice], Error>

private actor RefreshFixture {
    nonisolated let server: FakeDeviceServer
    nonisolated let discovery: DeviceDiscovery
    private let lists: HeldRefreshResults<ActualUSBMuxList>
    private let enrichments: HeldRefreshResults<LockdownEnrichment>
    private var refreshes: [Task<Void, Never>] = []
    private var trackedEnrichments: [Task<Void, Never>] = []

    init(server: FakeDeviceServer, discovery: DeviceDiscovery, lists: HeldRefreshResults<ActualUSBMuxList>, enrichments: HeldRefreshResults<LockdownEnrichment>) {
        self.server = server
        self.discovery = discovery
        self.lists = lists
        self.enrichments = enrichments
    }

    nonisolated var device: USBMuxDevice {
        USBMuxDevice(deviceID: server.deviceID, udid: server.serial, connectionType: "USB", productID: 4776, locationID: 1)
    }

    func beginRefresh() -> Task<Void, Never> {
        let discovery = discovery
        let task = Task { await discovery.refreshAll() }
        refreshes.append(task)
        return task
    }

    func success(_ index: Int) async throws -> [USBMuxDevice] {
        let lists = lists
        let actual = try await withTimeout(5, operation: "Waiting for an actual USBMux list result") { try await lists.arrival(index) }
        return try actual.get()
    }

    func failure(_ index: Int) async throws -> ToolkitError {
        let lists = lists
        let actual = try await withTimeout(5, operation: "Waiting for an actual USBMux list failure") { try await lists.arrival(index) }
        switch actual {
        case .success:
            throw ToolkitError(.internalInconsistency, message: "The fixture list unexpectedly succeeded before its listener was available.")
        case .failure(let error):
            let failure = try #require(error as? ToolkitError)
            #expect(failure.kind == .serviceUnavailable)
            return failure
        }
    }

    func releaseList(_ index: Int) async throws { try #require(await lists.release(index)) }

    func enrichment(_ index: Int) async throws -> LockdownEnrichment {
        let enrichments = enrichments
        return try await withTimeout(5, operation: "Waiting for actual enrichment after protocol cleanup") { try await enrichments.arrival(index) }
    }

    func captureEnrichment() async throws -> Task<Void, Never> {
        let tasks = await discovery.pendingEnrichmentTasks
        #expect(tasks.count == 1)
        let task = try #require(tasks.first)
        trackedEnrichments.append(task)
        return task
    }

    func releaseEnrichment(_ index: Int) async throws { try #require(await enrichments.release(index)) }

    func close() async {
        await lists.releaseAllAndFuture()
        await enrichments.releaseAllAndFuture()
        for task in refreshes { await task.value }
        for task in trackedEnrichments { await task.value }
        for task in await discovery.pendingEnrichmentTasks { await task.value }
        await discovery.stop()
        await server.stop()
        #expect(!server.hasDiscoveryListener)
        #expect(!FileManager.default.fileExists(atPath: server.directory.path))
    }
}

private func listOnlyConfiguration(_ server: FakeDeviceServer) -> DeviceDiscovery.Configuration {
    DeviceDiscovery.Configuration(usbmux: server.client, coreDevice: nil, simulators: nil, enrichWithLockdown: false, coreDeviceInterval: 30, fallbackSimulatorInterval: 120)
}

private func enrichedConfiguration(_ server: FakeDeviceServer) -> DeviceDiscovery.Configuration {
    DeviceDiscovery.Configuration(usbmux: server.client, coreDevice: nil, simulators: nil, enrichWithLockdown: true, coreDeviceInterval: 30, fallbackSimulatorInterval: 120)
}

private func withRefreshFixture(configuration: (FakeDeviceServer) -> DeviceDiscovery.Configuration, body: (RefreshFixture) async throws -> Void) async throws {
    let server = try FakeDeviceServer()
    server.listenSendsDetach = false
    let lists = HeldRefreshResults<ActualUSBMuxList>()
    let enrichments = HeldRefreshResults<LockdownEnrichment>()
    let discovery = DeviceDiscovery(configuration: configuration(server), enrichDevice: { device, client in
        let actual = await DeviceDiscovery.enrich(device, usbmux: client)
        return await enrichments.hold(actual)
    }, listUSBMuxDevices: { client in
        let actual: ActualUSBMuxList
        do { actual = .success(try await client.listDevices()) }
        catch { actual = .failure(error) }
        return try await lists.hold(actual).get()
    })
    let fixture = RefreshFixture(server: server, discovery: discovery, lists: lists, enrichments: enrichments)
    do {
        try await body(fixture)
        await fixture.close()
    } catch {
        await fixture.close()
        throw error
    }
}

/// Holds only completed actual operations. Delivery ignores cancellation; arrival waits remain cancellable.
private actor HeldRefreshResults<Value: Sendable> {
    private var values: [Value] = []
    private var held: [Int: CheckedContinuation<Value, Never>] = [:]
    private var arrivals: [UUID: (index: Int, continuation: CheckedContinuation<Value, Error>)] = [:]
    private var released = false

    func hold(_ actual: Value) async -> Value {
        values.append(actual)
        let index = values.count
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

    func arrival(_ index: Int) async throws -> Value {
        if values.indices.contains(index - 1) { return values[index - 1] }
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
        continuation.resume(returning: values[index - 1])
        return true
    }

    func releaseAllAndFuture() {
        released = true
        let pending = held
        held.removeAll()
        for (index, continuation) in pending { continuation.resume(returning: values[index - 1]) }
        let waiting = Array(arrivals.values)
        arrivals.removeAll()
        for waiter in waiting { waiter.continuation.resume(throwing: CancellationError()) }
    }
}
