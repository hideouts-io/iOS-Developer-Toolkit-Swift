import DeviceKit

/// A captured target whose location may still need clearing, even after an ambiguous write.
public struct LocationCleanupTarget: Sendable, Equatable, Identifiable {
    public let target: DeviceTarget
    public let clearFailure: String?

    public var id: String { "\(target.kind.rawValue):\(target.coreDeviceSelector)" }

    public init(target: DeviceTarget, clearFailure: String?) {
        self.target = target
        self.clearFailure = clearFailure
    }
}

/// Immutable cleanup responsibility, keyed by the selector captured at the command boundary.
public struct LocationCleanup: Sendable, Equatable {
    public let targets: [LocationCleanupTarget]

    public init(targets: [LocationCleanupTarget]) {
        self.targets = targets
    }

    /// A new write does not resolve an earlier failed cleanup for the same selector.
    public func capturing(_ target: DeviceTarget) -> Self {
        let previous = capturedTarget(for: target)
        let captured = LocationCleanupTarget(target: target, clearFailure: previous?.clearFailure)
        let remaining = targets.filter { $0.id != captured.id }
        return Self(targets: remaining + [captured])
    }

    public func capturedTarget(for target: DeviceTarget) -> LocationCleanupTarget? {
        let identity = LocationCleanupTarget(target: target, clearFailure: nil).id
        return targets.first { $0.id == identity }
    }

    /// Call only after the captured target's Clear command acknowledges success.
    public func clearing(_ target: DeviceTarget) -> Self {
        let identity = LocationCleanupTarget(target: target, clearFailure: nil).id
        return Self(targets: targets.filter { $0.id != identity })
    }

    public func recordingClearFailure(on target: DeviceTarget, message: String) -> Self {
        let identity = LocationCleanupTarget(target: target, clearFailure: nil).id
        return Self(targets: targets.map { captured in
            guard captured.id == identity else { return captured }
            return LocationCleanupTarget(target: captured.target, clearFailure: message)
        })
    }
}
