import Foundation

/// Tracks HomeKit reachability events and successful direct reads.
///
/// HomeKit can call `accessoryDidUpdateReachability(_:)` again without the
/// value flipping (for example after a hub reconnects), and a flapping Thread
/// node would otherwise flood the event log. Used on the main actor and
/// testable without `HMAccessory`, which has no public initializer.
@MainActor
final class ReachabilityTracker {
    private var lastKnown: [String: Bool] = [:]
    private var recovered: [String: UUID] = [:]
    private var pendingProbes: [String: Set<UUID>] = [:]

    /// Records the current reachability without reporting a change. Only fills
    /// in accessories that have no known value yet, so a delegate callback that
    /// is still queued behind a homes refresh is not swallowed by the refresh.
    func seed(accessoryID: String, reachable: Bool) {
        if lastKnown[accessoryID] == nil {
            lastKnown[accessoryID] = reachable
        }
    }

    /// Records a reachability observation from the delegate callback.
    /// Returns true when it differs from the last-known value, or when the
    /// accessory has never been seen (HomeKit only calls the delegate when it
    /// believes the value changed, so the first report is treated as real).
    func update(accessoryID: String, reachable: Bool) -> Bool {
        // Even a duplicate HomeKit callback supersedes a read-based correction.
        recovered.removeValue(forKey: accessoryID)
        pendingProbes.removeValue(forKey: accessoryID)
        let previous = lastKnown.updateValue(reachable, forKey: accessoryID)
        return previous != reachable
    }

    /// Last-known reachability, or nil if the accessory has not been seen.
    func lastKnownReachable(accessoryID: String) -> Bool? {
        lastKnown[accessoryID]
    }

    func reportedReachability(accessoryID: String, homeKitReachable: Bool) -> Bool {
        homeKitReachable || recovered[accessoryID] != nil
    }

    func read(
        accessoryID: String,
        homeKitReachable: Bool,
        allowRecovery: Bool,
        timeout: TimeInterval,
        onTimeout: @escaping @Sendable () -> Void = {},
        start: (@escaping @Sendable (Bool) -> Void) -> Void
    ) async -> CharacteristicReadAttestation {
        guard !Task.isCancelled, homeKitReachable || allowRecovery else {
            return .completed(succeeded: false)
        }
        if homeKitReachable {
            return await BoundedCharacteristicRead.run(timeout: timeout, onTimeout: onTimeout, start: start)
        }

        let probe = UUID()
        let previousRecovery = recovered[accessoryID]
        pendingProbes[accessoryID, default: []].insert(probe)
        let result = await BoundedCharacteristicRead.run(timeout: timeout, onTimeout: onTimeout, start: start)

        // A delegate event or removal invalidates all probes it supersedes.
        guard pendingProbes[accessoryID]?.remove(probe) != nil else { return result }
        if pendingProbes[accessoryID]?.isEmpty == true {
            pendingProbes.removeValue(forKey: accessoryID)
        }
        if result.succeeded {
            recovered[accessoryID] = probe
        } else if recovered[accessoryID] == previousRecovery {
            // A failed probe cannot erase a concurrent probe's successful read.
            recovered.removeValue(forKey: accessoryID)
        }
        return result
    }

    /// Drops accessories that are no longer in any home.
    func retain(accessoryIDs: Set<String>) {
        lastKnown = lastKnown.filter { accessoryIDs.contains($0.key) }
        recovered = recovered.filter { accessoryIDs.contains($0.key) }
        pendingProbes = pendingProbes.filter { accessoryIDs.contains($0.key) }
    }
}
