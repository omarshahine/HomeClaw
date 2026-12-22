import Foundation

/// Reads serial numbers from accessories, because HomeKit holds none after a restart of the Mac.
/// Each one is read once while HomeClaw runs. A read that failed is tried again later.
@MainActor
final class SerialNumberReader {
    struct Item {
        let id: UUID
        /// Returns whether the accessory answered with a serial number.
        let read: @MainActor () async -> Bool
    }

    /// Few enough that a large home does not overload HomeKit or a bridge.
    private static let batchSize = 6
    private static let retryDelay: Duration = .seconds(60)

    private(set) var readIDs: Set<UUID> = []
    private var lastAttempt: [UUID: SuspendingClock.Instant] = [:]
    private var isRunning = false

    /// Reads the items that were not read yet, in order. Calls `onRead` after each batch that gave
    /// a new serial number. Does nothing while an earlier call still runs.
    func read(_ items: [Item], now: SuspendingClock.Instant = .now, onRead: () -> Void) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        let due = items.filter { item in
            !readIDs.contains(item.id) && lastAttempt[item.id].map { now - $0 >= Self.retryDelay } ?? true
        }
        for start in stride(from: 0, to: due.count, by: Self.batchSize) {
            let batch = due[start..<min(start + Self.batchSize, due.count)]
            let reads = batch.map { item in
                lastAttempt[item.id] = now
                return (item.id, Task { await item.read() })
            }
            var hasNew = false
            for (id, read) in reads where await read.value {
                readIDs.insert(id)
                hasNew = true
            }
            if hasNew { onRead() }
        }
    }
}
