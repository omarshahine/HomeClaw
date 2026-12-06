import Foundation

/// HomeKit completions can remain pending forever. A callback race (rather
/// than a task group) lets the caller return without waiting for that callback.
enum BoundedCharacteristicRead {
    /// DispatchWorkItem.cancel is thread-safe; the immutable reference is
    /// shared between the timer and HomeKit's arbitrary callback queue.
    private final class Timer: @unchecked Sendable {
        let work: DispatchWorkItem
        init(_ body: @escaping @Sendable () -> Void) { work = DispatchWorkItem(block: body) }
    }
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    @MainActor
    static func run(
        timeout: TimeInterval,
        onTimeout: @escaping @Sendable () -> Void = {},
        start: (@escaping @Sendable (Bool) -> Void) -> Void
    ) async -> CharacteristicReadAttestation {
        let gate = Gate()
        return await withCheckedContinuation { continuation in
            let timer = Timer {
                guard gate.claim() else { return }
                onTimeout()
                continuation.resume(returning: .completed(succeeded: false))
            }
            start { succeeded in
                let observedAt = Date()
                guard gate.claim() else { return }
                timer.work.cancel()
                continuation.resume(returning: .completed(succeeded: succeeded, at: observedAt))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timer.work)
        }
    }
}
