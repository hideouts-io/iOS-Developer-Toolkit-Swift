import Foundation
import Testing
@testable import DeviceKit
import DeviceTestSupport
import ToolkitCore

@Suite("Device-channel read cancellation")
struct ChannelCancellationTests {
    @Test func alreadyCancelledReadDoesNotRegister() async throws {
        try await withCancellationServer(configure: { _ in }) { resources in
            let channel = try await resources.connectChannel()
            let entry = ReadEntryPermit()
            await resources.retain(entry: entry)
            let read = await resources.observe {
                await entry.hold()
                #expect(Task.isCancelled)
                return try await channel.read(exactly: 1, timeout: nil)
            }
            try await waitForEntry(entry)
            read.task.cancel()
            await entry.release()
            try await expectCancellation(read)
            #expect(!channel.inbound.hasPendingWaiter)
            try await verifyListDevices(on: channel, server: resources.server)
        }
    }

    @Test func cancelledRegisteredReadAllowsNextReply() async throws {
        try await withCancellationServer(configure: { _ in }) { resources in
            let channel = try await resources.connectChannel()
            let read = await resources.observe {
                try await channel.read(exactly: USBMuxProtocol.headerLength, timeout: nil)
            }
            try await waitForRegisteredRead(on: channel)
            read.task.cancel()
            try await expectCancellation(read)
            #expect(!channel.inbound.hasPendingWaiter)
            try await verifyListDevices(on: channel, server: resources.server)
        }
    }

    @Test func alreadyCancelledCompetingReadPreservesOwner() async throws {
        try await withCancellationServer(configure: { _ in }) { resources in
            let channel = try await resources.connectChannel()
            let owner = await resources.observe {
                try await USBMuxClient.readMessage(from: channel, timeout: nil)
            }
            try await waitForRegisteredRead(on: channel)
            let entry = ReadEntryPermit()
            await resources.retain(entry: entry)
            let competitor = await resources.observe {
                await entry.hold()
                #expect(Task.isCancelled)
                return try await channel.read(exactly: 1, timeout: nil)
            }
            try await waitForEntry(entry)
            competitor.task.cancel()
            await entry.release()
            try await expectCancellation(competitor)
            #expect(channel.inbound.hasPendingWaiter)
            try await sendListDevices(on: channel)
            let reply = try await owner.result()
            await owner.task.value
            try expectFixtureDevice(in: reply, server: resources.server)
        }
    }

    @Test func concurrentReadFailurePreservesOwner() async throws {
        try await withCancellationServer(configure: { _ in }) { resources in
            let channel = try await resources.connectChannel()
            let owner = await resources.observe {
                try await USBMuxClient.readMessage(from: channel, timeout: nil)
            }
            try await waitForRegisteredRead(on: channel)
            let competitor = await resources.observe {
                try await channel.read(exactly: 1, timeout: nil)
            }
            do {
                _ = try await competitor.result()
                Issue.record("A second reader unexpectedly used an occupied device connection.")
            } catch let error as ToolkitError where error.kind == .internalInconsistency {
                #expect(error.kind == .internalInconsistency)
            }
            await competitor.task.value
            #expect(channel.inbound.hasPendingWaiter)
            try await sendListDevices(on: channel)
            let reply = try await owner.result()
            await owner.task.value
            try expectFixtureDevice(in: reply, server: resources.server)
        }
    }

    @Test func cancelledSessionBodyClosesServiceBeforeReturning() async throws {
        try await withCancellationServer(configure: { server in
            server.serviceTLS = true
            server.register(service: "com.example.cancelled-read") { channel in
                _ = try await channel.read(exactly: 1, timeout: nil)
            }
        }) { resources in
            let (services, continuation) = AsyncThrowingStream<DeviceChannel, Error>.makeStream()
            let operation = await resources.observe {
                do {
                    return try await DeviceSession.with(resources.server.target, usbmux: resources.server.client) { session in
                        try await resources.retain(session: session)
                        let service = try await session.openService("com.example.cancelled-read", useEscrowBag: false)
                        try await resources.retain(channel: service.channel)
                        continuation.yield(service.channel)
                        continuation.finish()
                        return try await service.channel.read(exactly: 1, timeout: nil)
                    }
                } catch {
                    continuation.finish(throwing: error)
                    throw error
                }
            }
            let channel = try await withTimeout(5, operation: "Waiting for the actual session service") {
                for try await channel in services { return channel }
                throw ToolkitError(.internalInconsistency, message: "The session ended without publishing its service connection.")
            }
            try await waitForRegisteredRead(on: channel)
            operation.task.cancel()
            try await expectCancellation(operation)
            #expect(!channel.isActive)
            let name = try await DeviceSession.with(resources.server.target, usbmux: resources.server.client) { session in
                try await session.getValue(domain: nil, key: "DeviceName")
            }
            #expect(name == "Test iPhone")
        }
    }
}

private struct ReadObservation<Value: Sendable>: Sendable {
    let task: Task<Void, Never>
    let outcomes: AsyncThrowingStream<Value, Error>

    /// Cancelling the outcome wait releases its iterator; a stuck I/O task is closed separately.
    func result() async throws -> Value {
        let outcomes = outcomes
        return try await withTimeout(5, operation: "Waiting for the device read outcome") {
            for try await value in outcomes { return value }
            throw ToolkitError(.internalInconsistency, message: "The device read ended without an outcome.")
        }
    }
}

private actor CancellationResources {
    nonisolated let server: FakeDeviceServer
    private var channels: [DeviceChannel] = []
    private var sessions: [DeviceSession] = []
    private var tasks: [Task<Void, Never>] = []
    private var entries: [ReadEntryPermit] = []
    private var closing = false

    init(server: FakeDeviceServer) { self.server = server }

    func connectChannel() async throws -> DeviceChannel {
        let channel = try await DeviceChannel.connect(unixSocketPath: server.socketPath, description: "Controlled cancellation fixture", timeout: 5)
        try await retain(channel: channel)
        return channel
    }

    func retain(channel: DeviceChannel) async throws {
        if closing {
            await channel.close()
            throw CancellationError()
        }
        channels.append(channel)
    }

    func retain(session: DeviceSession) async throws {
        if closing {
            await session.close()
            throw CancellationError()
        }
        sessions.append(session)
    }

    func retain(entry: ReadEntryPermit) { entries.append(entry) }

    func observe<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) -> ReadObservation<Value> {
        let (outcomes, continuation) = AsyncThrowingStream<Value, Error>.makeStream()
        let task = Task {
            do {
                continuation.yield(try await operation())
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        tasks.append(task)
        return ReadObservation(task: task, outcomes: outcomes)
    }

    func close() async {
        closing = true
        for entry in entries { await entry.release() }
        for task in tasks { task.cancel() }
        for channel in channels {
            await channel.close()
            #expect(!channel.isActive)
        }
        for session in sessions { await session.close() }
        for task in tasks { await task.value }
        await server.stop()
        #expect(!FileManager.default.fileExists(atPath: server.directory.path))
    }
}

private func withCancellationServer(configure: (FakeDeviceServer) -> Void, body: (CancellationResources) async throws -> Void) async throws {
    let server = try FakeDeviceServer()
    let resources = CancellationResources(server: server)
    configure(server)
    do {
        try await server.start()
        try await body(resources)
        await resources.close()
    } catch {
        await resources.close()
        throw error
    }
}

private func expectCancellation<Value: Sendable>(_ read: ReadObservation<Value>) async throws {
    do {
        _ = try await read.result()
        Issue.record("The cancelled device read unexpectedly succeeded.")
    } catch is CancellationError {
        // The actual I/O task reported cancellation before teardown closed its channel.
    }
    await read.task.value
}

private func waitForRegisteredRead(on channel: DeviceChannel) async throws {
    try await withTimeout(5, operation: "Waiting for actual client read registration") {
        while !channel.inbound.hasPendingWaiter {
            try Task.checkCancellation()
            await Task.yield()
        }
    }
}

private func waitForEntry(_ entry: ReadEntryPermit) async throws {
    try await withTimeout(5, operation: "Waiting for controlled read entry") {
        while !(await entry.isHeld) {
            try Task.checkCancellation()
            await Task.yield()
        }
    }
}

private func sendListDevices(on channel: DeviceChannel) async throws {
    try await channel.write(try USBMuxProtocol.encode(USBMuxProtocol.request("ListDevices", extra: [:]), tag: 1))
}

private func verifyListDevices(on channel: DeviceChannel, server: FakeDeviceServer) async throws {
    try await sendListDevices(on: channel)
    let reply = try await USBMuxClient.readMessage(from: channel, timeout: 5)
    try expectFixtureDevice(in: reply, server: server)
}

private func expectFixtureDevice(in reply: PlistValue, server: FakeDeviceServer) throws {
    let entry = try #require(reply["DeviceList"]?.arrayValue?.first)
    let device = try #require(USBMuxDevice(message: entry))
    #expect(device.deviceID == server.deviceID)
    #expect(device.udid == server.udid)
}

/// Holds entry deliberately without reacting to cancellation; cleanup releases current or future entry.
private actor ReadEntryPermit {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    var isHeld: Bool { continuation != nil }

    func hold() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
