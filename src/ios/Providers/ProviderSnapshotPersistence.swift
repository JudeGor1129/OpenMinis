import Foundation

/// Orders complete snapshot commits; never publishes success for a failed DB
/// transaction. The next operation still runs after a failure. MainActor owns
/// the queue so enqueuing and the tail swap are a single synchronous operation.
@MainActor
final class ProviderSnapshotPersistence {
    private var tail: Task<Void, Never>?

    func enqueue(
        commit: @escaping @MainActor () async -> Bool,
        afterCommit: @escaping @MainActor () async -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) {
        let previous = tail
        tail = Task { @MainActor in
            await previous?.value
            guard await commit() else {
                onFailure()
                return
            }
            await afterCommit()
        }
    }

    /// Waits for the operations submitted before this call. Do not call from
    /// inside one of this queue's callbacks (that would await itself).
    func drain() async {
        let pending = tail
        await pending?.value
    }
}
