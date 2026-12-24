import Dispatch
import Foundation
import Testing
import ToolkitCore
import notify

/// A one-shot acknowledgement from xctrace's named recording-start notification.
struct DVTRecordingStart: Sendable {
    let name: String
    let registrationToken: Int32
    private let observation: LockedValue<Observation>

    private struct Observation: Sendable {
        var received: Bool
        var closed: Bool
    }

    init() throws {
        let name = "io.hideouts.idt.tests.dvt-recording-start.\(UUID().uuidString)"
        let observation = LockedValue(Observation(received: false, closed: false))
        let queue = DispatchQueue(label: "DVT recording-start notification")
        var token: Int32 = NOTIFY_TOKEN_INVALID
        let status = name.withCString {
            notify_register_dispatch($0, &token, queue) { _ in
                observation.withLock { value in
                    guard !value.closed, !value.received else { return }
                    value.received = true
                }
            }
        }
        guard status == NOTIFY_STATUS_OK else {
            throw ToolkitError(.commandFailed,
                               message: "The DVT recording-start notification could not be registered.",
                               recovery: "Check that macOS notification services are available, then run the test again.",
                               technicalDetail: "notify_register_dispatch status=\(status)")
        }
        self.name = name
        self.registrationToken = token
        self.observation = observation
    }

    var received: Bool { observation.current.received }

    /// Closes the observation before unregistering, so queued callbacks cannot acknowledge late.
    func cancel() -> UInt32 {
        let owned = observation.withLock { value in
            guard !value.closed else { return false }
            value.closed = true
            return true
        }
        guard owned else { return UInt32(NOTIFY_STATUS_INVALID_TOKEN) }
        return notify_cancel(registrationToken)
    }
}

@Suite("DVT recording start")
struct DVTRecordingStartTests {
    @Test(.timeLimit(.minutes(1)))
    func recordsOnlyTheMatchingNotification() async throws {
        let first = try DVTRecordingStart()
        defer {
            #expect(first.cancel() == NOTIFY_STATUS_OK)
            #expect(!notify_is_valid_token(first.registrationToken))
        }
        let second = try DVTRecordingStart()
        defer {
            #expect(second.cancel() == NOTIFY_STATUS_OK)
            #expect(!notify_is_valid_token(second.registrationToken))
        }
        #expect(first.name != second.name)
        #expect(!first.received && !second.received)
        #expect(notify_is_valid_token(first.registrationToken))
        #expect(notify_is_valid_token(second.registrationToken))
        try #require(second.name.withCString { notify_post($0) } == NOTIFY_STATUS_OK)
        try #require(await receivedRecordingStart(second))
        #expect(second.received)
        #expect(!first.received)
    }

    @Test(.timeLimit(.minutes(1)))
    func repeatedPostsKeepOneAcknowledgement() async throws {
        let observation = try DVTRecordingStart()
        defer {
            #expect(observation.cancel() == NOTIFY_STATUS_OK)
            #expect(!notify_is_valid_token(observation.registrationToken))
        }
        #expect(!observation.received)
        try #require(observation.name.withCString { notify_post($0) } == NOTIFY_STATUS_OK)
        try #require(await receivedRecordingStart(observation))
        try #require(observation.name.withCString { notify_post($0) } == NOTIFY_STATUS_OK)
        #expect(observation.received)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledRegistrationRejectsLaterNotifications() async throws {
        let cancelled = try DVTRecordingStart()
        #expect(cancelled.cancel() == NOTIFY_STATUS_OK)
        #expect(!notify_is_valid_token(cancelled.registrationToken))
        try #require(cancelled.name.withCString { notify_post($0) } == NOTIFY_STATUS_OK)
        let active = try DVTRecordingStart()
        defer {
            #expect(active.cancel() == NOTIFY_STATUS_OK)
            #expect(!notify_is_valid_token(active.registrationToken))
        }
        try #require(active.name.withCString { notify_post($0) } == NOTIFY_STATUS_OK)
        try #require(await receivedRecordingStart(active))
        #expect(!cancelled.received)
        #expect(cancelled.cancel() == NOTIFY_STATUS_INVALID_TOKEN)
    }

    @Test
    func cancellationReportsAnInvalidRegistrationToken() throws {
        let observation = try DVTRecordingStart()
        #expect(notify_cancel(observation.registrationToken) == NOTIFY_STATUS_OK)
        #expect(observation.cancel() == NOTIFY_STATUS_INVALID_TOKEN)
        #expect(!notify_is_valid_token(observation.registrationToken))
        #expect(!observation.received)
    }

    private func receivedRecordingStart(_ observation: DVTRecordingStart) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !observation.received {
            guard !Task.isCancelled, clock.now < deadline else { return false }
            await Task.yield()
        }
        return true
    }
}
