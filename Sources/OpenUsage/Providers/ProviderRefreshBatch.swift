/// One group refresh shares input reads. Manual single-card requests and later batches read anew.
struct ProviderRefreshBatch: Sendable {
    let codexOwners = SharedBatchRead<CodexHistoryHomes, CodexHistoryHomes.Owners>()
    let piEntries = SharedBatchRead<PiUsageScanner.Window, JSONLRead<PiUsageScanner.Entry>?>()
}

actor SharedBatchRead<Key: Hashable & Sendable, Value: Sendable> {
    private var reads: [Key: Task<Value, Never>] = [:]

    func value(for key: Key, read: @escaping @Sendable () async -> Value) async -> Value {
        if let pending = reads[key] { return await pending.value }
        // Cancelling one consumer must not cancel an in-flight read for another card.
        let task = Task(priority: .utility) { await read() }
        reads[key] = task
        return await task.value
    }
}
