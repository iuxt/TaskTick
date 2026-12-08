import Foundation
import SwiftData
import TaskTickCore

/// Enforces the retention preference automatically. Cleanup runs once during
/// launch and then daily, in bounded transactions that yield between batches.
/// The durable ScheduledTask.executionCount is left alone:
/// pruning diagnostic history must not re-arm an `afterCount` schedule.
@MainActor
final class LogRetentionManager {
    static let shared = LogRetentionManager()
    private static let fileQueue = DispatchQueue(label: "com.iuxt.tasktick.retention", qos: .utility)

    private var container: ModelContainer?
    private var timer: Timer?
    private var maintenance: Task<Void, Never>?

    private init() {}

    func start(container: ModelContainer) {
        self.container = container
        timer?.invalidate()
        runCleanup(repairExistingPaths: true)
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runCleanup() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        maintenance?.cancel()
    }

    func runCleanup(repairExistingPaths: Bool = false) {
        guard maintenance == nil, let container else { return }
        let configured = UserDefaults.standard.object(forKey: "logRetentionDays") as? Int ?? 30
        let days = max(0, configured)
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        maintenance = Task {
            defer { maintenance = nil }
            let deleted = await Self.deleteExpiredLogs(in: container, before: cutoff)
            if deleted > 0 {
                NSLog("Log retention removed \(deleted) expired execution log(s)")
            }
            if !Task.isCancelled {
                await TaskLogFiles.backfillHistory(in: container, repairExistingPaths: repairExistingPaths)
            }
        }
    }

    /// Internal for deterministic tests. Running rows are retained even if their
    /// start date is old; the executor/reconciler owns their terminal transition.
    static func deleteExpiredLogs(
        in container: ModelContainer,
        before cutoff: Date
    ) async -> Int {
        let runningRaw = ExecutionStatus.running.rawValue
        var descriptor = FetchDescriptor<ExecutionLog>(
            predicate: #Predicate { $0.startedAt < cutoff && $0.statusRaw != runningRaw }
        )
        descriptor.fetchLimit = 256
        descriptor.propertiesToFetch = [\.outputFilePath]
        let mainContext = container.mainContext
        var deleted = 0
        do {
            while !Task.isCancelled && !DatabaseBackup.shared.isRestoring {
                let batch = try autoreleasepool {
                    let context = ModelContext(container)
                    let logs = try context.fetch(descriptor)
                    guard !logs.isEmpty else { return (count: 0, filePaths: [String]()) }

                    // Native batch deletion leaves registered objects untouched.
                    // Remove any objects used by the UI through their owning context
                    // first, so SwiftData also invalidates selections and relationships.
                    let registered: [ExecutionLog] = logs.compactMap {
                        mainContext.registeredModel(for: $0.persistentModelID)
                    }
                    if !registered.isEmpty {
                        let paths = registered.compactMap(\.outputFilePath)
                        try mainContext.transaction {
                            for log in registered { mainContext.delete(log) }
                        }
                        return (count: registered.count, filePaths: paths)
                    }

                    let filePaths = logs.compactMap(\.outputFilePath)
                    let ids = logs.map(\.persistentModelID)
                    // Compare the status again in the store. This path doesn't
                    // rewrite the related task or materialize its history.
                    try context.delete(model: ExecutionLog.self, where: #Predicate {
                        ids.contains($0.persistentModelID) && $0.startedAt < cutoff && $0.statusRaw != runningRaw
                    })
                    return (count: logs.count, filePaths: filePaths)
                }
                guard batch.count > 0 else { break }
                deleted += batch.count
                if !batch.filePaths.isEmpty {
                    await withCheckedContinuation { continuation in
                        fileQueue.async {
                            for path in batch.filePaths {
                                try? FileManager.default.removeItem(atPath: path)
                            }
                            continuation.resume()
                        }
                    }
                }
                await Task.yield()
            }
        } catch {
            NSLog("⚠️ Automatic log cleanup failed: \(error.localizedDescription)")
        }
        return deleted
    }
}
