import Foundation

/// A cancellable one-shot action on the main actor. Tests can deliver deadlines explicitly.
@MainActor
struct DelayScheduler {
    typealias Cancel = @MainActor () -> Void
    let schedule: @MainActor (Duration, @escaping @MainActor () -> Void) -> Cancel

    static let live = DelayScheduler { delay, action in
        let task = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            action()
        }
        return { task.cancel() }
    }
}
