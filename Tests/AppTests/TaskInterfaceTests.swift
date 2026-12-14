import Foundation
import Testing
import TaskTickCore
@testable import TaskTickApp

@Suite("Task interface")
struct TaskInterfaceTests {
    @Test("Task type and name filters must both match")
    func filtering() {
        let task = ScheduledTask(name: "Daily Backup")
        #expect(TaskKindFilter.scheduled.includes(task, search: "BACKup"))
        #expect(!TaskKindFilter.scheduled.includes(task, search: "report"))
        #expect(!TaskKindFilter.manual.includes(task))
        task.isManualOnly = true
        #expect(TaskKindFilter.manual.includes(task, search: "daily"))
        #expect(!TaskKindFilter.scheduled.includes(task))
        task.isBackgroundService = true
        #expect(TaskKindFilter.background.includes(task))
        #expect(!TaskKindFilter.manual.includes(task))
        #expect(TaskKindFilter.all.includes(task))
    }

    @Test("Manual menu lists recent manual tasks and excludes services")
    func manualMenu() {
        let old = ScheduledTask(name: "old")
        let recent = ScheduledTask(name: "recent")
        let service = ScheduledTask(name: "service")
        let scheduled = ScheduledTask(name: "scheduled")
        for task in [old, recent, service] { task.isManualOnly = true }
        service.isBackgroundService = true
        old.createdAt = Date(timeIntervalSince1970: 100)
        recent.createdAt = Date(timeIntervalSince1970: 10)
        recent.lastManualRunAt = Date(timeIntervalSince1970: 300)
        let tasks = [old, scheduled, service, recent]
        #expect(MenuBarTaskSelection.manualTasks(from: tasks, limit: 3).map(\.name) == ["recent", "old"])
        #expect(MenuBarTaskSelection.manualTasks(from: tasks, limit: 1).first == recent)
    }

    @Test("Default timeout preserves Settings numbers, including unlimited, and launch arguments")
    func timeoutDefault() throws {
        let suite = "TaskTickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TaskEditorView.defaultTimeout(in: defaults) == 300)
        defaults.set(42, forKey: "defaultTimeout")
        #expect(TaskEditorView.defaultTimeout(in: defaults) == 42)
        defaults.set(-1, forKey: "defaultTimeout")
        #expect(TaskEditorView.defaultTimeout(in: defaults) == -1)
        defaults.set("45", forKey: "defaultTimeout")
        #expect(TaskEditorView.defaultTimeout(in: defaults) == 45)
    }

    @Test("A script needs more than a shebang, whitespace or comments")
    func scriptContent() {
        #expect(!TaskEditorView.hasCommand(""))
        #expect(!TaskEditorView.hasCommand("#!/bin/zsh\n   \n# TODO"))
        #expect(!TaskEditorView.hasCommand("#!/bin/bash\r\n\t"))
        #expect(TaskEditorView.hasCommand("#!/usr/bin/env python3\nprint(42)"))
        #expect(TaskEditorView.hasCommand("echo '#'"))
    }

    @Test("A failure highlights stderr and falls back to useful stdout")
    func outputSummary() {
        let log = ExecutionLog()
        log.stdout = "Starting"
        log.stderr = "Connection lost"
        for status in [ExecutionStatus.failure, .timeout] {
            log.status = status
            #expect(TaskDetailView.outputSummary(log) == "Connection lost")
        }
        log.stderr = " \n"
        #expect(TaskDetailView.outputSummary(log) == "Starting")
        log.stderr = "Warning"
        log.status = .success
        #expect(TaskDetailView.outputSummary(log) == "Starting")
        log.stdout = nil
        #expect(TaskDetailView.outputSummary(log) == "Warning")
    }
}
