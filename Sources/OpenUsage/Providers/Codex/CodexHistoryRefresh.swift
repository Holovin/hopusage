import Foundation

/// A single local scan can outlive a quota refresh. Never start overlapping scans, and consume the
/// completed result on the next refresh if it misses this one's short wait budget. Unlike a task
/// group, this bounded wait does not wait for a scanner that ignores cancellation to unwind.
///
/// `key` names the inputs the scan was started with (the Fallback Model). A scan running or finished
/// for another key was computed for an old setting: it is dropped and a scan for the current key
/// starts, so a reset never publishes totals priced the old way.
@MainActor
final class CodexHistoryRefresh<Value: Sendable, Key: Equatable & Sendable> {
    private var task: Task<Void, Never>?
    private var completed: Value?
    private var taskKey: Key?
    /// The current waits. A finished scan cancels them, which wakes the waiters early. More than one
    /// only when a refresh starts while a timed-out one is still unwinding.
    private var waitTimers: Set<Task<Void, Never>> = []

    deinit { task?.cancel() }

    func value(wait: Duration, key: Key, operation: @escaping @MainActor () async -> Value) async -> Value? {
        guard !Task.isCancelled else { return nil }
        if task != nil, taskKey != key {
            task?.cancel()
            task = nil
            completed = nil
        }
        if task == nil {
            taskKey = key
            task = Task(priority: .utility) { [weak self] in
                let value = await operation()
                guard !Task.isCancelled else { return }
                self?.completed = value
                self?.waitTimers.forEach { $0.cancel() }
            }
        }
        if completed == nil, wait > .zero {
            // Never await the scan itself: it may ignore cancellation.
            let timer = Task<Void, Never> { try? await Task.sleep(for: wait) }
            waitTimers.insert(timer)
            defer { waitTimers.remove(timer) }
            await withTaskCancellationHandler {
                await timer.value
            } onCancel: {
                timer.cancel()
            }
        }
        guard !Task.isCancelled, taskKey == key, let result = completed else { return nil }
        completed = nil
        task = nil
        return result
    }
}
