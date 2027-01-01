import Foundation

/// Holds the first requests until all expected peers enter. The timeout only releases a broken,
/// sequential implementation so that the test can report its actual peak instead of hanging.
actor ConcurrentRequestProbe {
    let expected: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var timer: Task<Void, Never>?
    private var released = false
    private(set) var peak = 0

    init(expected: Int) { self.expected = expected }

    func enter() async {
        guard !released else { return }
        if timer == nil {
            timer = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                release()
            }
        }
        await withCheckedContinuation { waiter in
            waiting.append(waiter)
            peak = waiting.count
            if peak == expected { release() }
        }
    }

    private func release() {
        released = true
        timer?.cancel()
        timer = nil
        for waiter in waiting { waiter.resume() }
        waiting = []
    }
}
