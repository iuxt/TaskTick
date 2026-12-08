import Foundation
import SwiftData
import Testing
import TaskTickCore
@testable import TaskTickApp

@Suite("Automatic log retention")
struct LogRetentionManagerTests {
    @Test("Expired finished logs are removed without resetting execution count", arguments: [true, false])
    @MainActor
    func removesOnlyExpiredFinishedLogs(inMemory: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await validateCleanup(in: directory, inMemory: inMemory)
    }

    @MainActor
    private func validateCleanup(in directory: URL, inMemory: Bool) async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let configuration = inMemory
            ? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            : ModelConfiguration(schema: schema, url: directory.appendingPathComponent("test.store"))
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)
        let task = ScheduledTask(name: "retention")
        task.executionCount = 42
        context.insert(task)
        let unrelated = ScheduledTask(name: "unrelated limited task")
        unrelated.executionCount = 20
        unrelated.endRepeatType = .afterCount
        unrelated.endRepeatCount = 20
        context.insert(unrelated)

        let oldFinished = ExecutionLog(task: task)
        oldFinished.startedAt = Date(timeIntervalSince1970: 100)
        oldFinished.status = .success
        let oldRunning = ExecutionLog(task: task)
        oldRunning.startedAt = Date(timeIntervalSince1970: 100)
        oldRunning.status = .running
        let recentFinished = ExecutionLog(task: task)
        recentFinished.startedAt = Date(timeIntervalSince1970: 300)
        recentFinished.status = .success
        let oldURL = directory.appendingPathComponent("old.log")
        let runningURL = directory.appendingPathComponent("running.log")
        let recentURL = directory.appendingPathComponent("recent.log")
        for (log, url) in [(oldFinished, oldURL), (oldRunning, runningURL), (recentFinished, recentURL)] {
            log.outputFilePath = url.path
            try Data("output".utf8).write(to: url)
        }
        context.insert(oldFinished)
        context.insert(oldRunning)
        context.insert(recentFinished)
        let additionalExpired = inMemory ? 0 : 260
        for _ in 0..<additionalExpired {
            let log = ExecutionLog(task: task)
            log.startedAt = oldFinished.startedAt
            log.status = .failure
            context.insert(log)
        }
        try context.save()

        let latest = try context.fetch(ExecutionLog.history(for: task.id, limit: 1))
        #expect(latest.map(\.id) == [recentFinished.id])
        #expect(try context.fetchCount(ExecutionLog.history(for: task.id)) == 3 + additionalExpired)
        #expect(try context.fetch(ExecutionLog.history(for: unrelated.id, limit: 1)).isEmpty)

        let oldID = oldFinished.id
        let registered = try #require(try container.mainContext.fetch(
            FetchDescriptor<ExecutionLog>(predicate: #Predicate { $0.id == oldID })
        ).first)
        let deleted = await LogRetentionManager.deleteExpiredLogs(
            in: container,
            before: Date(timeIntervalSince1970: 200)
        )
        #expect(deleted == 1 + additionalExpired)
        #expect(registered.modelContext == nil)

        let verification = ModelContext(container)
        let remaining = try verification.fetch(FetchDescriptor<ExecutionLog>())
        #expect(Set(remaining.map(\.id)) == Set([oldRunning.id, recentFinished.id]))
        let savedTasks = try verification.fetch(FetchDescriptor<ScheduledTask>())
        let savedTask = try #require(savedTasks.first(where: { $0.id == task.id }))
        #expect(savedTask.executionCount == 42)
        #expect(Set(savedTask.executionLogs.map(\.id)) == Set([oldRunning.id, recentFinished.id]))
        let untouched = try #require(savedTasks.first(where: { $0.id == unrelated.id }))
        #expect(untouched.executionCount == 20)
        let nextRun = TaskScheduler.shared.computeNextRunDate(for: untouched)
        #expect(nextRun == nil)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(try String(contentsOf: runningURL, encoding: .utf8) == "output")
        #expect(try String(contentsOf: recentURL, encoding: .utf8) == "output")
    }
}
