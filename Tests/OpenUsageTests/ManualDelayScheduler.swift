import Foundation
@testable import OpenUsage

@MainActor
final class ManualDelayScheduler {
    private var now = Duration.zero
    private var pending: [(id: UUID, due: Duration, action: @MainActor () -> Void)] = []
    var pendingCount: Int { pending.count }

    var scheduler: DelayScheduler {
        DelayScheduler { [self] delay, action in
            let id = UUID()
            pending.append((id, now + delay, action))
            return { [weak self] in self?.pending.removeAll { $0.id == id } }
        }
    }

    func advance(by duration: Duration) {
        now += duration
        while let index = pending.indices.filter({ pending[$0].due <= now }).min(by: { pending[$0].due < pending[$1].due }) {
            let timer = pending.remove(at: index)
            timer.action()
        }
    }
}
