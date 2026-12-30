import DeviceKit
import Foundation
import Observation
import ToolkitCore
import ToolkitFeatures

@Observable
@MainActor
final class LocationModel {
    var latitudeText = "37.3349"
    var longitudeText = "-122.0090"
    var linkText = ""
    var nudgeMetres: Double = 100
    var savedLocations: [SavedLocation] = []
    var newPlaceName = ""

    var waypointsText = "37.3349,-122.0090\n37.3318,-122.0312"
    var travelPreset: TravelPreset = .walk
    var customSpeedKmh: Double = 25
    var routeIntervalSeconds = 2
    var routeTraversals = 1
    var generatedRoute: GeneratedRoute?

    var gpxInspection: GPXInspection?
    var ignoreRecordedTiming = false
    var fixedIntervalSeconds: Double = 1
    var jitterMilliseconds = 0

    var playbackProgress: (index: Int, total: Int)?
    var playbackTarget: DeviceTarget?
    private(set) var cleanup = LocationCleanup(targets: [])
    private(set) var isTerminating = false
    private var playbackTask: Task<Void, Never>?
    private var playbackID: UUID?
    private(set) var playbackOutcome: OperationOutcome?
    private var isClearing = false
    private var clearWaiters: [CheckedContinuation<Void, Never>] = []
    private var isMutating = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []

    let evidenceDirectory: URL

    init() {
        evidenceDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/\(ToolkitVersion.applicationName) Location Logs")
        // Screenshot mode shows sample places so personal saved places never appear in docs.
        savedLocations = ScreenshotHarness.isCapturing
            ? [SavedLocation(name: "Apple Park", coordinates: Coordinates(latitude: 37.3349, longitude: -122.0090)),
               SavedLocation(name: "London Eye", coordinates: Coordinates(latitude: 51.5033, longitude: -0.1196))]
            : (try? LocationLab.loadSavedLocations()) ?? []
    }

    init(evidenceDirectory: URL, savedLocations: [SavedLocation]) {
        self.evidenceDirectory = evidenceDirectory
        self.savedLocations = savedLocations
    }

    var coordinates: Coordinates? {
        try? LocationLab.validate(latitude: latitudeText, longitude: longitudeText)
    }

    var speedKmh: Double { travelPreset.speedKmh ?? customSpeedKmh }

    var cleanupTargets: [LocationCleanupTarget] { cleanup.targets }

    var needsTerminationCleanup: Bool {
        isMutating || isPlaying || isClearing || !cleanupTargets.isEmpty
    }

    /// Adds the coordinate in the latitude and longitude fields to the end of the route.
    func addCurrentWaypoint(app: AppModel) {
        do {
            let current = try LocationLab.validate(latitude: latitudeText, longitude: longitudeText)
            waypointsText = LocationLab.appendingWaypoint(current, to: waypointsText)
            generatedRoute = nil
        } catch {
            app.present(error)
        }
    }

    func show(_ coordinates: Coordinates) {
        latitudeText = String(format: "%.6f", coordinates.latitude)
        longitudeText = String(format: "%.6f", coordinates.longitude)
    }

    func importLink(app: AppModel) {
        do {
            show(try LocationLab.parseLocationInput(linkText))
            linkText = ""
        } catch {
            app.present(error)
        }
    }

    func nudge(_ direction: CompassDirection, app: AppModel) {
        do {
            let origin = try LocationLab.validate(latitude: latitudeText, longitude: longitudeText)
            show(try Geodesy.move(origin, bearing: direction.bearing, distance: nudgeMetres))
        } catch {
            app.present(error)
        }
    }

    func savePlace(app: AppModel) {
        do {
            let coordinates = try LocationLab.validate(latitude: latitudeText, longitude: longitudeText)
            savedLocations = try LocationLab.adding(newPlaceName, coordinates, to: savedLocations)
            try LocationLab.storeSavedLocations(savedLocations)
            newPlaceName = ""
        } catch {
            app.present(error)
        }
    }

    func removePlace(_ place: SavedLocation, app: AppModel) {
        savedLocations.removeAll { $0 == place }
        do { try LocationLab.storeSavedLocations(savedLocations) } catch { app.present(error) }
    }

    private func log(_ event: String, status: String, target: DeviceTarget, mechanism: String, coordinates: Coordinates? = nil, gpx: GPXInspection? = nil, detail: String) {
        try? LocationLab.append(LocationEvidenceEvent(event: event, status: status, deviceIdentifier: target.udid, deviceName: target.name, deviceKind: target.kind.rawValue, osVersion: target.osVersion, mechanism: mechanism, latitude: coordinates?.latitude, longitude: coordinates?.longitude, gpxPath: gpx?.url.path, gpxSHA256: gpx?.sha256, detail: detail), to: evidenceDirectory)
    }

    // MARK: Device operations

    func setLocation(app: AppModel, target: DeviceTarget) async {
        guard beginMutation(app: app) else { return }
        defer { finishMutation() }
        let coordinates: Coordinates
        do { coordinates = try LocationLab.validate(latitude: latitudeText, longitude: longitudeText) } catch { app.present(error); return }
        let controller = app.executor.location
        let mechanism = controller.mechanism(for: target).rawValue
        cleanup = cleanup.capturing(target)
        let succeeded = await app.run("Set simulated location", workspace: .location, target: target, transport: mechanism) { _ in
            try await controller.set(latitude: coordinates.latitude, longitude: coordinates.longitude, on: target)
            return true
        }
        log("set", status: succeeded == true ? "succeeded" : "failed", target: target, mechanism: mechanism, coordinates: coordinates, detail: "")
        if succeeded == true {
            app.statusMessage = "\(target.name) now reports \(coordinates.formatted)."
        }
    }

    func clear(app: AppModel, target: DeviceTarget) async {
        guard !isClearing, !isTerminating else {
            app.present(ToolkitError.invalidInput("Location cleanup is already in progress. Wait for it to finish."))
            return
        }
        guard cleanup.capturedTarget(for: target) != nil else {
            presentUntrackedTarget(app: app, target: target)
            return
        }
        isClearing = true
        defer { finishClear() }
        await stopPlaybackAndWait()
        if isMutating {
            await withCheckedContinuation { mutationWaiters.append($0) }
        }
        _ = await clearCapturedTarget(app: app, target: target)
    }

    /// Refuses new location writes before termination awaits firmware or cleanup work.
    func beginTermination() {
        isTerminating = true
    }

    func cancelTermination() {
        isTerminating = false
    }

    /// Existing writes and cleanup settle before every retained target is attempted.
    /// Failure preserves the target and keeps the app open for an explicit retry.
    func clearAllForTermination(app: AppModel) async -> Bool {
        guard isTerminating else {
            app.present(ToolkitError(.internalInconsistency, message: "Location cleanup was requested before quitting began.", recovery: "Try quitting again.", technicalDetail: nil))
            return false
        }
        while isClearing {
            await withCheckedContinuation { clearWaiters.append($0) }
        }
        isClearing = true
        defer { finishClear() }
        await stopPlaybackAndWait()
        if isMutating {
            await withCheckedContinuation { mutationWaiters.append($0) }
        }
        let targets = cleanupTargets.map(\.target)
        for target in targets {
            _ = await clearCapturedTarget(app: app, target: target)
        }
        guard cleanupTargets.isEmpty else {
            app.present(ToolkitError(.commandFailed, message: "Location cleanup remains unresolved for \(cleanupTargets.count) target(s). The app will remain open.", recovery: "Use Clear beside each retained location target, then try quitting again.", technicalDetail: nil))
            return false
        }
        return true
    }

    private func clearCapturedTarget(app: AppModel, target: DeviceTarget) async -> Bool {
        guard let captured = cleanup.capturedTarget(for: target) else {
            presentUntrackedTarget(app: app, target: target)
            return false
        }
        let target = captured.target
        let controller = app.executor.location
        let mechanism = controller.mechanism(for: target).rawValue
        let failure = LockedValue<String?>(nil)
        let succeeded = await app.run("Clear simulated location", workspace: .location, target: target, transport: mechanism) { _ in
            do {
                try await controller.clear(on: target)
                return true
            } catch {
                failure.withLock { $0 = (error as? ToolkitError)?.message ?? "Location cleanup did not complete. Try Clear again." }
                throw error
            }
        }
        let failureMessage = failure.current
        log("clear", status: succeeded == true ? "succeeded" : "failed", target: target, mechanism: mechanism, detail: failureMessage ?? "")
        if succeeded == true {
            cleanup = cleanup.clearing(target)
            app.statusMessage = "\(target.name) uses its real location again."
            return true
        }
        cleanup = cleanup.recordingClearFailure(on: target, message: failureMessage ?? "Location cleanup did not complete. Try Clear again.")
        app.statusMessage = "\(target.name)'s location cleanup is unresolved. Try Clear again."
        return false
    }

    private func presentUntrackedTarget(app: AppModel, target: DeviceTarget) {
        app.present(ToolkitError(.invalidInput, message: "This session has no captured location cleanup for \(target.name).", recovery: "Use Clear beside a retained location target.", technicalDetail: nil))
    }

    private func finishClear() {
        isClearing = false
        let waiters = clearWaiters
        clearWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    // MARK: Routes

    func buildRoute(app: AppModel) {
        do {
            generatedRoute = try LocationLab.buildRoute(waypoints: try LocationLab.parseRouteWaypoints(waypointsText), speedKmh: speedKmh, intervalSeconds: routeIntervalSeconds, traversalCount: routeTraversals, startTime: Date())
        } catch {
            generatedRoute = nil
            app.present(error)
        }
    }

    /// Starts constant-speed movement handled by the device service (iOS 17+ and simulators).
    func startNativeRoute(app: AppModel, target: DeviceTarget) async {
        guard beginMutation(app: app) else { return }
        defer { finishMutation() }
        let waypoints: [Coordinates]
        do { waypoints = try LocationLab.parseRouteWaypoints(waypointsText) } catch { app.present(error); return }
        let controller = app.executor.location
        let speed = speedKmh / 3.6
        let interval = Double(routeIntervalSeconds)
        let mechanism = controller.mechanism(for: target).rawValue
        cleanup = cleanup.capturing(target)
        let succeeded = await app.run("Start simulated route", workspace: .location, target: target, transport: mechanism) { _ in
            try await controller.startRoute(waypoints.map { ($0.latitude, $0.longitude) }, speedMetresPerSecond: speed, intervalSeconds: interval, on: target)
            return true
        }
        log("route", status: succeeded == true ? "succeeded" : "failed", target: target, mechanism: mechanism, coordinates: waypoints.first, detail: "\(waypoints.count) waypoints at \(Int(speedKmh)) km/h")
        if succeeded == true {
            app.statusMessage = "\(target.name) is moving along the route."
        }
    }

    // MARK: GPX

    func inspectGPX(_ url: URL, app: AppModel) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            gpxInspection = try LocationLab.inspectGPX(at: url)
        } catch {
            gpxInspection = nil
            app.present(error)
        }
    }

    var isPlaying: Bool { playbackTask != nil }

    func startPlayback(app: AppModel, target: DeviceTarget) {
        guard playbackTask == nil, !isClearing, !isMutating, !isTerminating else {
            app.present(ToolkitError.invalidInput("A location operation is still running or stopping. Wait for it to finish before starting playback."))
            return
        }
        guard let inspection = gpxInspection else { return }
        let timing: PlaybackTiming = ignoreRecordedTiming ? .fixedInterval(seconds: fixedIntervalSeconds) : .recorded(jitterMilliseconds: jitterMilliseconds)
        let playback: GPXPlayback
        do {
            playback = try GPXPlayback(points: inspection.points, timing: timing, target: target, controller: app.executor.location)
        } catch {
            app.present(error)
            return
        }
        let id = UUID()
        playbackID = id
        playbackTarget = target
        cleanup = cleanup.capturing(target)
        playbackOutcome = nil
        let mechanism = app.executor.location.mechanism(for: target).rawValue
        log("gpx-play", status: "started", target: target, mechanism: mechanism, coordinates: inspection.firstPoint, gpx: inspection, detail: "\(inspection.trackPointCount) points")
        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await app.run("GPX playback", workspace: .location, target: target, transport: mechanism, outputPaths: [inspection.url.path]) { operation in
                try await playback.runReportingWrites { index, total in
                    operation.report("Point \(index) of \(total)", progress: Double(index) / Double(total))
                    await self.recordPlaybackWrite(id: id, target: target, index: index, total: total)
                }
                return true
            }
            let state = await playback.state
            guard self.playbackID == id else { return }
            let outcome: OperationOutcome
            let detail: String
            switch state {
            case .finished:
                outcome = .succeeded
                detail = "\(inspection.trackPointCount) points sent"
            case .stopped:
                outcome = .cancelled
                detail = "\(self.playbackProgress?.index ?? 0) of \(inspection.trackPointCount) points sent"
            case .failed(let message):
                outcome = .failed
                detail = message
            case .idle, .playing:
                outcome = .failed
                detail = "Playback ended before its location source completed."
            }
            self.log("gpx-play", status: outcome == .succeeded ? "finished" : outcome.rawValue, target: target, mechanism: mechanism, gpx: inspection, detail: detail)
            self.playbackOutcome = outcome
            self.playbackID = nil
            self.playbackTask = nil
            self.playbackProgress = nil
            self.playbackTarget = nil
        }
    }

    func stopPlayback() {
        playbackTask?.cancel()
    }

    /// Clear waits for the captured source and its successful-write reports to settle.
    private func stopPlaybackAndWait() async {
        guard let task = playbackTask else { return }
        stopPlayback()
        await task.value
    }

    private func recordPlaybackWrite(id: UUID, target: DeviceTarget, index: Int, total: Int) {
        guard playbackID == id else { return }
        playbackProgress = (index, total)
        cleanup = cleanup.capturing(target)
    }

    private func beginMutation(app: AppModel) -> Bool {
        guard !isClearing, !isMutating, !isPlaying, !isTerminating else {
            app.present(ToolkitError.invalidInput("A location operation is still running or stopping. Wait for it to finish before changing location."))
            return false
        }
        isMutating = true
        return true
    }

    private func finishMutation() {
        isMutating = false
        let waiters = mutationWaiters
        mutationWaiters = []
        for waiter in waiters { waiter.resume() }
    }
}
