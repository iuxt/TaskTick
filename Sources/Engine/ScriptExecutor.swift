import Foundation
import SwiftData
import TaskTickCore

/// Strip ANSI escape sequences and terminal control codes.
/// Safe for plain text — only removes invisible control characters.
func stripANSI(_ text: String) -> String {
    decodeProcessOutput(Data(text.utf8))
}

/// Strip ANSI codes, simulate \r overwrites, and collapse consecutive empty lines.
/// Use for final output (not live streaming).
func cleanTerminalOutput(_ text: String) -> String {
    var cleaned = stripANSI(text)
    // Simulate \r: for lines containing \r, keep only the text after the last \r
    if cleaned.contains("\r") {
        cleaned = cleaned
            .components(separatedBy: "\n")
            .map { line in
                guard line.contains("\r") else { return line }
                let parts = line.components(separatedBy: "\r")
                return parts.last(where: { !$0.isEmpty }) ?? ""
            }
            .joined(separator: "\n")
    }
    // Collapse runs of blank lines into a single blank line
    cleaned = cleaned.replacingOccurrences(
        of: "\\n{3,}",
        with: "\n\n",
        options: .regularExpression
    )
    return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Decode process output data, stripping ANSI escape sequences at the byte level first
/// to avoid corrupted multi-byte UTF-8 sequences (ANSI codes can split CJK characters).
func decodeProcessOutput(_ data: Data) -> String {
    var decoder = ProcessOutputDecoder()
    return decoder.decode(data) + decoder.finish()
}

/// Executes shell scripts using Process (NSTask) with async output capture.
@MainActor
final class ScriptExecutor: ObservableObject {

    @Published var runningProcesses: [UUID: Process] = [:]
    /// Separate from running processes so Stop remains available during backoff.
    @Published private(set) var serviceRestartDates: [UUID: Date] = [:]

    /// Processes that were running when a previous TaskTick session ended
    /// and we re-acquired on launch. Retain the PID and start-time fingerprint — no Foundation
    /// `Process`, no live output capture. Cancellation works via direct
    /// signals to the process group.
    @Published private(set) var adoptedProcesses: [UUID: ProcessReconciler.Identity] = [:]

    static let shared = ScriptExecutor()
    private let executionSemaphore = DispatchSemaphore(value: 8)
    private var stoppedServiceIDs: Set<UUID> = []
    private var serviceRestartTasks: [UUID: Task<Void, Never>] = [:]
    private var serviceRestartBackoffs: [UUID: ServiceRestartBackoff] = [:]

    private var adoptedContexts: [UUID: ModelContext] = [:]
    private var adoptedStopTasks: [UUID: Task<Void, Never>] = [:]
    private var adoptedStopGroups: [UUID: ProcessReconciler.GroupIdentity] = [:]

    private var activeLogs: [UUID: ExecutionLog] = [:]
    private var executionOutputs: [UUID: PipeOutputBuffer] = [:]
    private var executionContexts: [UUID: ModelContext] = [:]
    private var executionControls: [UUID: ExecutionControl] = [:]
    private(set) var isSuspendedForRestore = false

    init() {}

    /// Reconcile logs left in `.running` state by a previous session.
    /// Four cases:
    ///   1. log.pid == nil → legacy entry pre-dating this feature. Mark cancelled.
    ///   2. PID dead       → process exited while we were down. Mark cancelled.
    ///   3. PID alive, lstart mismatch → PID was recycled to a different
    ///      process. Mark cancelled. NEVER signal — the new owner may be
    ///      anything (Safari, etc.) and killing it would be catastrophic.
    ///   4. PID alive, lstart match → adopt. The scheduler reserves these IDs
    ///      before dispatching any time-based or launch-triggered work.
    func reconcileRunningLogs(in context: ModelContext) {
        let runningRaw = ExecutionStatus.running.rawValue
        let descriptor = FetchDescriptor<ExecutionLog>(
            predicate: #Predicate { $0.statusRaw == runningRaw }
        )
        guard let logs = try? context.fetch(descriptor), !logs.isEmpty else { return }

        let now = Date()
        var adopted = 0
        var cancelled = 0

        for log in logs {
            defer {
                if log.task?.isBackgroundService == true, log.status != .running {
                    context.delete(log)
                }
            }
            if let taskID = log.task?.id, activeLogs[taskID] != nil || adoptedProcesses[taskID] != nil { continue }
            guard let pid = log.pid, let recordedStart = log.processStartTime else {
                // Case 1: legacy entry
                log.status = .cancelled
                log.finishedAt = now
                if log.durationMs == nil {
                    log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
                }
                cancelled += 1
                continue
            }

            if !ProcessReconciler.isAlive(pid: pid) {
                // Case 2: process exited
                log.status = .cancelled
                log.finishedAt = now
                if log.durationMs == nil {
                    log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
                }
                if (log.stderr ?? "").isEmpty {
                    log.stderr = "[TaskTick] Process \(pid) exited while the app was not running. Exit code unknown."
                }
                cancelled += 1
                continue
            }

            let currentStart = ProcessReconciler.startTime(pid: pid)
            guard currentStart == recordedStart else {
                // Case 3: PID recycled — do NOT touch the live process
                log.status = .cancelled
                log.finishedAt = now
                if log.durationMs == nil {
                    log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
                }
                if (log.stderr ?? "").isEmpty {
                    log.stderr = "[TaskTick] PID \(pid) was recycled by macOS to a different process; this log's owner is presumed dead."
                }
                cancelled += 1
                continue
            }

            // Case 4: adopt
            if let taskID = log.task?.id {
                adoptedProcesses[taskID] = ProcessReconciler.Identity(pid: pid, startTime: recordedStart)
                adoptedContexts[taskID] = context
                if (log.stdout ?? "").isEmpty == false {
                    log.stdout = (log.stdout ?? "") +
                        "\n\n[TaskTick] App was restarted while this script kept running. Output capture is paused — Stop will still work."
                }
                adopted += 1
            } else {
                // Orphan log (task was deleted) — clean up
                log.status = .cancelled
                log.finishedAt = now
                cancelled += 1
            }
        }

        try? context.save()

        if adopted > 0 || cancelled > 0 {
            NSLog("Reconcile: adopted \(adopted) running process(es), cancelled \(cancelled) stale log(s)")
        }
    }

    /// Run a task's script and return the execution log entry.
    @discardableResult
    func execute(task: ScheduledTask, triggeredBy: TriggerType = .manual, modelContext: ModelContext) async -> ExecutionLog {
        // A restore replaces task identities. Reject new runs during the swap,
        // including queued UI requests that still hold a deleted task afterward.
        guard !isSuspendedForRestore, task.modelContext != nil else {
            let log = ExecutionLog(triggeredBy: triggeredBy)
            log.status = .cancelled
            log.finishedAt = Date()
            return log
        }
        // All entry points share this guard, including simultaneous runs from different windows.
        if let active = activeLogs[task.id] { return active }
        if adoptedProcesses[task.id] != nil,
           let active = task.executionLogs.first(where: { $0.status == .running }) {
            return active
        }
        if task.isBackgroundService {
            stoppedServiceIDs.remove(task.id)
            serviceRestartTasks.removeValue(forKey: task.id)?.cancel()
            if triggeredBy == .manual {
                serviceRestartBackoffs.removeValue(forKey: task.id)
            }
        }
        // Mark as running so every UI surface (list dot animation, menu bar
        // spinner, detail view stop button) reacts consistently regardless of
        // which entry point triggered the run. Set is idempotent, so callers
        // that also insert (TaskScheduler.fireTask) stay correct.
        TaskScheduler.shared.runningTaskIDs.insert(task.id)
        serviceRestartDates.removeValue(forKey: task.id)
        let executionTaskID = task.id
        let startTime = Date()
        let log = ExecutionLog(task: task, triggeredBy: triggeredBy)
        // Keep every consumer (logs, detail view and menu-bar uptime) on the
        // exact same start instant for this launch. This is reset for each
        // supervised service restart because every restart creates a new log.
        log.startedAt = startTime
        let executionLogID = log.id
        activeLogs[executionTaskID] = log
        executionContexts[executionLogID] = modelContext
        executionControls[executionTaskID] = ExecutionControl()
        defer {
            activeLogs.removeValue(forKey: executionTaskID)
            executionOutputs.removeValue(forKey: executionTaskID)
            executionContexts.removeValue(forKey: executionLogID)
            executionControls.removeValue(forKey: executionTaskID)
            runningProcesses.removeValue(forKey: executionTaskID)
            TaskScheduler.shared.runningTaskIDs.remove(executionTaskID)
        }
        modelContext.insert(log)
        // This is a durable execution counter, not a mirror of retained logs.
        // Automatic retention can safely prune history without changing an
        // `afterCount` schedule's already-consumed occurrences.
        if !task.isBackgroundService {
            task.executionCount += 1
        }
        // Bump the manual-run recency NOW (not at end) so long-running scripts
        // — dev servers, watchers, anything that runs for hours — surface to
        // the top of the lists immediately when the user hits play, instead
        // of staying buried until the process eventually exits.
        if triggeredBy == .manual {
            task.lastManualRunAt = startTime
        }
        do { try modelContext.save() } catch { NSLog("⚠️ ScriptExecutor save failed: \(error)") }

        // Capture task properties before going off main actor
        let shell = task.shell
        let preRunCommand = task.preRunCommand
        let workingDirectory = task.workingDirectory
        let envVars = task.environmentVariables
        let timeoutSeconds = task.timeoutSeconds
        let taskId = task.id
        let ignoreExitCode = task.ignoreExitCode
        let taskName = task.name
        let isBackgroundService = task.isBackgroundService
        let isManualOnly = task.isManualOnly
        let serviceLogEnabled = task.serviceLogEnabled
        let serviceLogPath = task.serviceLogPath
        let serviceLogMaxBytes = Int64(max(1, task.serviceLogMaxSizeMB)) * 1_048_576
        let serviceLogRotationCount = max(0, task.serviceLogRotationCount)
        let notifyOnSuccess = task.notifyOnSuccess
        let notifyOnFailure = task.notifyOnFailure
        let notifyOnlyWhenOutput = task.notifyOnlyWhenOutput
        let strongReminder = task.strongReminder
        // Switch off → empty template → every channel keeps its default wording,
        // while the text the user wrote stays on the task for later.
        let notificationTemplate = task.notificationTemplateEnabled ? task.notificationTemplate : ""
        let logId = log.id

        // Preparation failures use the same finalization, notifications and
        // service supervision as failures from an actual child process.
        var temporaryScriptDirectory: URL?
        defer {
            if let temporaryScriptDirectory { try? FileManager.default.removeItem(at: temporaryScriptDirectory) }
        }
        var preparationError: String?
        var scriptBody = task.scriptBody
        var effectiveShell = shell
        if let filePath = task.scriptFilePath, !filePath.isEmpty {
            do {
                let content = try String(contentsOfFile: filePath, encoding: .utf8)
                let resolved = Self.resolveFileExecution(fileContent: content, filePath: filePath, uiShell: shell)
                effectiveShell = resolved.shell
                scriptBody = resolved.body
            } catch {
                preparationError = "Cannot read script file: \(filePath)"
            }
        } else if Self.parseShebangInvocation(from: scriptBody) != nil {
            do {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("tasktick-script-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                temporaryScriptDirectory = directory
                let file = directory.appendingPathComponent("script")
                try scriptBody.write(to: file, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                let resolved = Self.resolveFileExecution(fileContent: scriptBody, filePath: file.path, uiShell: shell)
                effectiveShell = resolved.shell
                scriptBody = resolved.body
            } catch {
                preparationError = "Cannot prepare inline script: \(error.localizedDescription)"
            }
        }

        // Prepend pre-run commands (e.g. proxy exports) into the same shell invocation
        // so exported env vars are visible to the script that follows.
        let finalScript: String = {
            let trimmed = preRunCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? scriptBody : trimmed + "\n" + scriptBody
        }()

        LiveOutputManager.shared.startTracking(taskId: taskId, waitForRegistration: true)

        // Scheduled jobs always get a distinct file matching their recent-run
        // row. Manual scripts and background services retain their log settings.
        let logFileWriter = await Task.detached(priority: .utility) { () -> LogFileWriter? in
            if isBackgroundService {
                guard serviceLogEnabled else { return nil }
                return LogFileWriter(
                    taskName: taskName, taskId: taskId, path: serviceLogPath,
                    append: true, maximumBytes: serviceLogMaxBytes,
                    rotationCount: serviceLogRotationCount
                )
            }
            if !isManualOnly {
                guard let url = LogFileWriter.executionFileURL(
                    taskName: taskName, logId: logId, startedAt: startTime
                ) else { return nil }
                let writer = LogFileWriter(
                    taskName: taskName, path: url.path,
                    maximumBytes: LogFileWriter.scheduledRunMaximumBytes, truncateAtLimit: true
                )
                let header = "Task: \(taskName)\nStarted: \(startTime.ISO8601Format())\nTrigger: \(triggeredBy.rawValue)\n\n"
                writer?.append(Data(header.utf8))
                return writer
            }
            let enabled = UserDefaults.standard.object(forKey: "logs.streamManualToFile") as? Bool ?? true
            guard enabled else { return nil }
            return LogFileWriter(taskName: taskName, taskId: taskId)
        }.value
        // File creation yields the main actor. A task may be deleted while its
        // writer is being opened; do not resurrect it or leave an orphan file.
        guard task.modelContext != nil else {
            logFileWriter?.close()
            if let url = logFileWriter?.fileURL { try? FileManager.default.removeItem(at: url) }
            LiveOutputManager.shared.stopTracking(taskId: taskId)
            let cancelled = ExecutionLog(triggeredBy: triggeredBy)
            cancelled.status = .cancelled
            cancelled.finishedAt = Date()
            return cancelled
        }
        if !isBackgroundService, !isManualOnly, let logFileWriter {
            log.outputFilePath = logFileWriter.fileURL.path
            do { try modelContext.save() } catch { NSLog("⚠️ Log path save failed: \(error)") }
        }

        var result: ProcessResult
        if let preparationError {
            LiveOutputManager.shared.appendStderr(taskId: taskId, data: Data(preparationError.utf8))
            logFileWriter?.append(Data(preparationError.utf8), stream: .stderr)
            logFileWriter?.close()
            result = ProcessResult(stdout: "", stderr: preparationError, exitCode: nil, status: .failure)
        } else {
            result = await runProcess(
                shell: effectiveShell,
                script: finalScript,
                workingDirectory: workingDirectory,
                environmentVariables: envVars,
                timeoutSeconds: timeoutSeconds,
                taskId: taskId,
                logId: logId,
                ignoreExitCode: ignoreExitCode,
                logFileWriter: logFileWriter,
                captureLimitBytes: ExecutionLog.maxOutputSize
            )
        }

        // A Clear may arrive after the worker captured its final result but
        // before this continuation resumes. Do not restore pre-clear output.
        if let output = executionOutputs[taskId], result.outputGeneration != output.generation {
            result = ProcessResult(stdout: "", stderr: "", exitCode: result.exitCode, status: result.status)
        }

        let endTime = Date()
        let durationMs = Int(endTime.timeIntervalSince(startTime) * 1000)

        // After await, task or log may have been deleted (user deleted task during execution).
        // Re-fetch from context to check they still exist before writing.
        let logDescriptor = FetchDescriptor<ExecutionLog>(predicate: #Predicate { $0.id == logId })
        let taskDescriptor = FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == taskId })
        let fetchedLog = try? modelContext.fetch(logDescriptor).first
        let fetchedTask = try? modelContext.fetch(taskDescriptor).first

        // Services persist only the running process identity for crash recovery.
        // Their completed output stays in the live buffer, without run history.
        let completedLog = isBackgroundService ? ExecutionLog(triggeredBy: triggeredBy) : fetchedLog
        if let completedLog {
            completedLog.id = logId
            completedLog.startedAt = startTime
            completedLog.stdout = ExecutionLog.truncateOutput(result.stdout)
            completedLog.stderr = ExecutionLog.truncateOutput(result.stderr)
            completedLog.exitCode = result.exitCode
            completedLog.status = result.status
            completedLog.finishedAt = endTime
            completedLog.durationMs = durationMs
            do {
                try TaskLogFiles.materializeHistoryFile(for: completedLog)
            } catch {
                NSLog("⚠️ History log file update failed: \(error)")
            }
        }
        if isBackgroundService, let fetchedLog {
            modelContext.delete(fetchedLog)
        }

        if let fetchedTask {
            if !isBackgroundService {
                fetchedTask.lastRunAt = endTime
            }
            // Note: lastManualRunAt is set at task START (above) so running
            // scripts surface immediately. No need to update it again here.
            fetchedTask.updatedAt = endTime
        }

        do { try modelContext.save() } catch { NSLog("⚠️ ScriptExecutor save failed: \(error)") }
        LiveOutputManager.shared.stopTracking(taskId: taskId, preservingOutput: isBackgroundService && fetchedTask != nil)

        // Send notification using pre-captured properties (safe even if task was deleted)
        let globalNotificationsEnabled = UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true
        let durationText = "\(L10n.tr("notification.duration")) \(ExecutionLog.formatDuration(durationMs))"

        // A task's custom reminder text (issue #48) is rendered once and shared
        // by system notifications and the strong reminder below
        // so the same run reads identically wherever the user sees it. nil
        // means "no template configured": each channel keeps its own wording.
        let customBody = NotificationTemplate.render(
            notificationTemplate,
            context: NotificationTemplate.Context(
                taskName: taskName,
                stdout: result.stdout,
                stderr: result.stderr,
                exitCode: result.exitCode,
                durationMs: durationMs,
                succeeded: result.status == .success
            )
        )
        let customNotificationBody = customBody.map(NotificationTemplate.clampForNotification)

        if globalNotificationsEnabled && notifyOnFailure && (result.status == .failure || result.status == .timeout) {
            let exitInfo = "Exit code: \(result.exitCode ?? -1)"
            let stderrLine = result.stderr.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
            let body = customNotificationBody
                ?? [exitInfo, durationText, stderrLine].filter { !$0.isEmpty }.joined(separator: " · ")
            let title = "[\(L10n.tr("notification.failed"))] \(taskName)"
            NotificationManager.shared.sendNotification(title: title, body: body)
        } else if globalNotificationsEnabled && notifyOnSuccess && result.status == .success {
            // "Notify only when output present" mode: polling scripts stay silent on
            // empty runs and only chirp when they `echo` something meaningful.
            // Whitespace-only stdout counts as no output (a script ending in a stray
            // newline shouldn't fire a notification).
            let trimmedStdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !(notifyOnlyWhenOutput && trimmedStdout.isEmpty) {
                // Prefer stdout, fall back to stderr when stdout has no meaningful content
                let outputSource = ScriptExecutor.hasMeaningfulContent(result.stdout) ? result.stdout : result.stderr
                let outputLine = NotificationTemplate.firstMeaningfulLine(of: outputSource)
                let body = [durationText, outputLine].filter { !$0.isEmpty }.joined(separator: " · ")
                let title = "[\(L10n.tr("notification.succeeded"))] \(taskName)"
                let resolvedBody = customNotificationBody
                    ?? (body.isEmpty ? L10n.tr("notification.success") : body)
                NotificationManager.shared.sendNotification(title: title, body: resolvedBody)
            }
        }

        // Strong reminder: show floating panel with the custom reminder text, or
        // the full output when the task has no template.
        // Prefer stdout (actual results); fall back to stderr only if stdout is truly empty
        if result.status == .success && strongReminder {
            let trimmedStdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            // The panel scrolls, so it shows the unclamped text.
            let output = customBody ?? (trimmedStdout.isEmpty ? result.stderr : result.stdout)
            StrongReminderPanel.shared.show(
                taskName: taskName,
                output: output,
                durationMs: durationMs
            )
        }

        if isBackgroundService {
            scheduleServiceRestartIfNeeded(taskId: taskId, lastStatus: result.status,
                                          runDuration: endTime.timeIntervalSince(startTime), context: modelContext)
        }

        return completedLog ?? log
    }

    /// Remove completed scheduled-run files and history, preserving the durable
    /// execution count so clearing diagnostics cannot re-arm a limited schedule.
    /// Active runs and streaming tasks truncate in place so writing continues.
    /// The active sink also drops pending UI batches before clearing its file.
    func clearLogs(for task: ScheduledTask, in context: ModelContext) throws {
        let isScheduled = !task.isManualOnly && !task.isBackgroundService
        let activeOutput = executionOutputs[task.id]
        let activeURL = activeOutput?.fileWriter?.fileURL
        let activeFiles = Set(activeURL.map { LogFileWriter.filesIncludingArchives(at: $0) } ?? [])
        let runningFiles = Set(task.executionLogs.compactMap { log -> URL? in
            guard log.status == .running, let path = log.outputFilePath else { return nil }
            return URL(fileURLWithPath: path)
        })
        for url in TaskLogFiles.urls(for: task) where !activeFiles.contains(url) {
            if isScheduled && !runningFiles.contains(url) {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } else {
                try LogFileWriter.truncate(url)
            }
        }
        if let activeOutput {
            try activeOutput.clear()
            if let buffer = LiveOutputManager.shared.outputBuffer(for: task.id) {
                LiveOutputManager.shared.outputChanged(taskId: task.id, buffer: buffer)
            }
        } else {
            LiveOutputManager.shared.clear(taskId: task.id)
        }
        for log in task.executionLogs where log.modelContext != nil {
            if isScheduled && log.status != .running {
                context.delete(log)
            } else {
                log.stdout = nil
                log.stderr = nil
            }
        }
        try context.save()
    }

    /// Re-launch a managed background command with exponential backoff.
    /// A user Stop (or app shutdown) records an explicit suppression marker,
    /// so an in-flight process completion can never resurrect the service.
    private func scheduleServiceRestartIfNeeded(
        taskId: UUID, lastStatus: ExecutionStatus, runDuration: TimeInterval, context: ModelContext
    ) {
        guard !isSuspendedForRestore, !stoppedServiceIDs.contains(taskId) else { return }
        let descriptor = FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == taskId })
        guard let service = try? context.fetch(descriptor).first,
              service.isEnabled,
              service.isBackgroundService else {
            serviceRestartBackoffs.removeValue(forKey: taskId)
            return
        }

        let shouldRestart: Bool = switch service.serviceRestartPolicy {
        case .never: false
        case .onFailure: lastStatus != .success
        case .always: true
        }
        guard shouldRestart else {
            serviceRestartBackoffs.removeValue(forKey: taskId)
            return
        }

        var backoff = serviceRestartBackoffs[taskId] ?? ServiceRestartBackoff()
        let delay = backoff.nextDelay(initialDelay: service.serviceRestartDelaySeconds, runDuration: runDuration)
        serviceRestartBackoffs[taskId] = backoff
        serviceRestartTasks.removeValue(forKey: taskId)?.cancel()
        serviceRestartDates[taskId] = Date().addingTimeInterval(delay)
        serviceRestartTasks[taskId] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.serviceRestartTasks.removeValue(forKey: taskId)
            guard !self.isSuspendedForRestore,
                  !self.stoppedServiceIDs.contains(taskId),
                  !TaskScheduler.shared.runningTaskIDs.contains(taskId) else {
                self.serviceRestartDates.removeValue(forKey: taskId)
                self.serviceRestartBackoffs.removeValue(forKey: taskId)
                return
            }
            let descriptor = FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == taskId })
            guard let service = try? context.fetch(descriptor).first,
                  service.isEnabled,
                  service.isBackgroundService,
                  service.serviceRestartPolicy == .always
                    || (service.serviceRestartPolicy == .onFailure && lastStatus != .success) else {
                self.serviceRestartBackoffs.removeValue(forKey: taskId)
                self.serviceRestartDates.removeValue(forKey: taskId)
                return
            }
            // execute marks the run active before clearing the waiting state.
            _ = await self.execute(task: service, triggeredBy: .launch, modelContext: context)
        }
    }

    /// Cancel a running task. Hits both the immediate child (zsh) and the
    /// whole process group so descendants like `node`, `python`, etc. don't
    /// orphan when zsh exits without forwarding SIGTERM.
    ///
    /// Adopted entries (re-acquired from a previous session) only have a
    /// PID and fingerprint — no `Process` object, no waitpid (we're not the parent).
    /// They get SIGTERM with a 3s SIGKILL escalation; we don't waitpid
    /// because launchd has the parent slot.
    func cancel(taskId: UUID) {
        stoppedServiceIDs.insert(taskId)
        serviceRestartTasks.removeValue(forKey: taskId)?.cancel()
        serviceRestartDates.removeValue(forKey: taskId)
        serviceRestartBackoffs.removeValue(forKey: taskId)
        // A queued execution has a control too: Stop prevents it from spawning.
        // The worker owns signals and escalation, even after the leader exits.
        executionControls[taskId]?.requestStop(.cancelled)

        if let identity = adoptedProcesses[taskId] {
            guard adoptedStopTasks[taskId] == nil else { return }
            let group = identity.captureGroup()
            adoptedStopGroups[taskId] = group
            group?.signal(SIGTERM)
            adoptedStopTasks[taskId] = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, self.adoptedProcesses[taskId] == identity else { return }
                group?.signal(SIGKILL)
                if let context = self.adoptedContexts.removeValue(forKey: taskId) {
                    self.finalizeAdoptedLog(taskId: taskId,
                        reason: "[TaskTick] Adopted process \(identity.pid) was stopped by user.", in: context)
                    try? context.save()
                }
                self.adoptedProcesses.removeValue(forKey: taskId)
                self.adoptedStopTasks.removeValue(forKey: taskId)
                self.adoptedStopGroups.removeValue(forKey: taskId)
                TaskScheduler.shared.runningTaskIDs.remove(taskId)
            }
        }
    }

    /// Adopted runs have no waiting worker. Polling supplies their completion
    /// path, including supervision; explicit Stop retains ownership until KILL.
    func pollAdoptedProcesses(in context: ModelContext) -> Set<UUID> {
        var exited: Set<UUID> = []
        let snapshot = adoptedProcesses
        for (taskId, identity) in snapshot {
            guard adoptedStopTasks[taskId] == nil, !identity.isCurrent else { continue }
            adoptedProcesses.removeValue(forKey: taskId)
            let owningContext = adoptedContexts.removeValue(forKey: taskId) ?? context
            let startedAt = activeLogs[taskId]?.startedAt
                ?? (try? owningContext.fetch(FetchDescriptor<ExecutionLog>(
                    predicate: #Predicate { $0.task?.id == taskId && $0.statusRaw == "running" }
                )).first?.startedAt)
            TaskScheduler.shared.runningTaskIDs.remove(taskId)
            finalizeAdoptedLog(taskId: taskId,
                reason: "[TaskTick] Adopted process \(identity.pid) exited externally.", in: owningContext)
            do { try owningContext.save() }
            catch { NSLog("⚠️ Adopted process finalization failed: \(error)") }
            // No waitpid relationship survives app restart, so the exit code
            // is unknown. Treat it as an abnormal exit for onFailure/always.
            scheduleServiceRestartIfNeeded(taskId: taskId, lastStatus: .cancelled,
                                          runDuration: startedAt.map { Date().timeIntervalSince($0) } ?? 0,
                                          context: owningContext)
            exited.insert(taskId)
        }
        return exited
    }

    /// Walk the most-recent `.running` log for `taskId` to a `.cancelled`
    /// terminal state. Used after we signal an adopted process — we don't
    /// have a `Process.waitUntilExit` to flush the log row for us.
    private func finalizeAdoptedLog(taskId: UUID, reason: String, in ctx: ModelContext) {
        let runningRaw = ExecutionStatus.running.rawValue
        var descriptor = FetchDescriptor<ExecutionLog>(
            predicate: #Predicate { $0.statusRaw == runningRaw && $0.task?.id == taskId },
            sortBy: [SortDescriptor(\ExecutionLog.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        guard let log = try? ctx.fetch(descriptor).first else { return }
        if log.task?.isBackgroundService == true {
            ctx.delete(log)
            return
        }
        let now = Date()
        log.status = .cancelled
        log.finishedAt = now
        if log.durationMs == nil {
            log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
        }
        if (log.stderr ?? "").isEmpty {
            log.stderr = reason
        }
    }

    /// Quiesce execution before replacing the store's task records. Keep the
    /// main actor free while workers terminate children, drain pipes and save
    /// their final logs. New runs remain blocked until resumeAfterRestore().
    func suspendAndDrainForRestore() async {
        isSuspendedForRestore = true
        let ids = Set(activeLogs.keys)
            .union(adoptedProcesses.keys)
            .union(serviceRestartTasks.keys)
        for id in ids { cancel(taskId: id) }
        while !activeLogs.isEmpty || !adoptedProcesses.isEmpty {
            // Cancellation of the caller must not permit an early store swap.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                    continuation.resume()
                }
            }
        }
    }

    func resumeAfterRestore() {
        isSuspendedForRestore = false
    }

    /// Synchronously terminate every running script. Designed for app-quit:
    /// SIGTERM the whole tree, give it `graceful` seconds to clean up, then
    /// SIGKILL anything still alive. Blocks the caller — ok during
    /// applicationWillTerminate, since the app is dying anyway.
    ///
    /// Adopted processes (re-acquired from a previous session, with recorded fingerprints)
    /// go through the same two-stage flow via process-group signals.
    func cancelAll(graceful: TimeInterval = 0.3) {
        for control in executionControls.values { control.requestStop(.cancelled) }
        stoppedServiceIDs.formUnion(executionControls.keys)
        stoppedServiceIDs.formUnion(runningProcesses.keys)
        stoppedServiceIDs.formUnion(adoptedProcesses.keys)
        for restartTask in serviceRestartTasks.values { restartTask.cancel() }
        serviceRestartTasks.removeAll()
        serviceRestartDates.removeAll()
        serviceRestartBackoffs.removeAll()
        let processSnapshot = Array(runningProcesses.values)
        // Reuse an in-flight Stop's group proof if its leader already exited.
        let adoptedSnapshot = adoptedProcesses.compactMap { taskId, identity in
            adoptedStopGroups[taskId] ?? identity.captureGroup()
        }
        for stopTask in adoptedStopTasks.values { stopTask.cancel() }
        adoptedStopTasks.removeAll()
        adoptedStopGroups.removeAll()
        adoptedContexts.removeAll()
        runningProcesses.removeAll()
        adoptedProcesses.removeAll()

        guard !processSnapshot.isEmpty || !adoptedSnapshot.isEmpty else { return }

        for process in processSnapshot where process.isRunning {
            let pid = process.processIdentifier
            kill(-pid, SIGTERM)
            process.terminate()
        }
        for group in adoptedSnapshot {
            group.signal(SIGTERM)
        }

        Thread.sleep(forTimeInterval: graceful)

        for process in processSnapshot {
            let pid = process.processIdentifier
            kill(-pid, SIGKILL)
            if process.isRunning { kill(pid, SIGKILL) }
        }
        for group in adoptedSnapshot {
            group.signal(SIGKILL)
        }
    }

    /// Persist the running process's PID + start-time fingerprint to its
    /// ExecutionLog row. The worker captures the fingerprint off the main
    /// actor, then this method writes through the context that owns the run.
    private func persistRunningPID(logId: UUID, pid: Int32, startTime: String?) {
        guard let ctx = executionContexts[logId] else { return }
        let desc = FetchDescriptor<ExecutionLog>(predicate: #Predicate { $0.id == logId })
        if let live = try? ctx.fetch(desc).first {
            live.pid = pid
            live.processStartTime = startTime
            try? ctx.save()
        }
    }

    // MARK: - Private

    /// Thread-safe buffer for collecting pipe output from readabilityHandler closures.
    private final class PipeOutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let _stdout = MutableDataBox()
        private let _stderr = MutableDataBox()
        private let maximumBytes: Int?
        let fileWriter: LogFileWriter?
        private let batcher: IOBatcher?
        private var outputGeneration = 0

        init(maximumBytes: Int?, fileWriter: LogFileWriter?, batcher: IOBatcher?) {
            self.maximumBytes = maximumBytes
            self.fileWriter = fileWriter
            self.batcher = batcher
        }

        var generation: Int {
            lock.lock(); defer { lock.unlock() }
            return outputGeneration
        }

        func clear() throws {
            lock.lock(); defer { lock.unlock() }
            try fileWriter?.clear(includingArchives: true)
            _stdout.data.removeAll(keepingCapacity: true)
            _stderr.data.removeAll(keepingCapacity: true)
            batcher?.clear()
            outputGeneration += 1
        }

        func appendStdout(_ data: Data) {
            lock.lock()
            append(data, to: _stdout)
            fileWriter?.append(data)
            batcher?.appendStdout(data)
            lock.unlock()
        }

        func appendStderr(_ data: Data) {
            lock.lock()
            append(data, to: _stderr)
            fileWriter?.append(data, stream: .stderr)
            batcher?.appendStderr(data)
            lock.unlock()
        }

        private func append(_ incoming: Data, to box: MutableDataBox) {
            box.data.append(incoming)
            if let maximumBytes, box.data.count > maximumBytes {
                box.data.removeFirst(box.data.count - maximumBytes)
            }
        }

        func read() -> (stdout: Data, stderr: Data, generation: Int) {
            lock.lock()
            let result = (_stdout.data, _stderr.data, outputGeneration)
            lock.unlock()
            return result
        }

        private final class MutableDataBox: @unchecked Sendable {
            var data = Data()
        }
    }

    struct ShebangInvocation: Sendable, Equatable {
        let executable: String
        let arguments: [String]
    }

    /// Extract the interpreter and its arguments from a shebang line.
    ///
    /// - `#!/opt/homebrew/bin/bash` → `/opt/homebrew/bin/bash` (must exist on disk)
    /// - `#!/usr/bin/env python3` → `python3` — a *bare name*, deliberately left for the
    ///   wrapping shell to resolve at run time. By then `runProcess` has applied Homebrew's
    ///   shellenv, so it lands on the same binary the user gets in an interactive terminal.
    ///   Resolving it here against the app's own PATH would pick /usr/bin/python3 (3.9)
    ///   instead — the exact mismatch the brewPrefix in `runProcess` exists to avoid.
    ///
    /// Returns nil when there's no shebang, or an absolute interpreter doesn't exist.
    nonisolated static func parseShebangInvocation(from script: String) -> ShebangInvocation? {
        guard let firstLine = script.components(separatedBy: .newlines).first,
              firstLine.hasPrefix("#!") else { return nil }
        let interpreterLine = firstLine.dropFirst(2).trimmingCharacters(in: .whitespaces)
        var parts = interpreterLine.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard let first = parts.first, !first.isEmpty else { return nil }

        if first == "/usr/bin/env" {
            parts.removeFirst()
            if parts.first == "-S" {
                parts.removeFirst()
            }
            // Identify the language for validation. Execution preserves the
            // entire env invocation below instead of discarding these options.
            while let token = parts.first {
                if token == "-u" || token == "--unset" {
                    guard parts.count >= 2 else { return nil }
                    parts.removeFirst(2)
                } else if token.hasPrefix("-") || token.contains("=") {
                    parts.removeFirst()
                } else {
                    break
                }
            }
            guard let executable = parts.first, !executable.isEmpty else { return nil }
            return ShebangInvocation(executable: executable, arguments: Array(parts.dropFirst()))
        }

        if FileManager.default.isExecutableFile(atPath: first) {
            return ShebangInvocation(executable: first, arguments: Array(parts.dropFirst()))
        }
        return nil
    }

    /// Compatibility convenience for validation and interpreter classification.
    nonisolated static func parseShebang(from script: String) -> String? {
        parseShebangInvocation(from: script)?.executable
    }

    /// Shell prelude that drops a run into the user's interactive environment:
    /// Homebrew's shellenv, then the rc file matching the shell.
    ///
    /// Shared by execution and validation so `python3` / `node` / `jq` resolve to the
    /// same binaries in both. Without the Homebrew part they fall back to the system
    /// copies (e.g. /usr/bin/python3 3.9) rather than what's on the user's interactive
    /// $PATH — the mismatch that once surfaced as "script output gets truncated" when
    /// an inline python3 hit a syntax feature newer than 3.9.
    nonisolated static func environmentPrelude(for shell: String) -> String {
        let fm = FileManager.default
        let isCShell = ["csh", "tcsh"].contains((shell as NSString).lastPathComponent)
        let brewPrefix: String
        if fm.isExecutableFile(atPath: "/opt/homebrew/bin/brew") {
            brewPrefix = isCShell
                ? "eval `/opt/homebrew/bin/brew shellenv csh`; "
                : "eval \"$(/opt/homebrew/bin/brew shellenv 2>/dev/null)\"; "
        } else if fm.isExecutableFile(atPath: "/usr/local/bin/brew") {
            brewPrefix = isCShell
                ? "eval `/usr/local/bin/brew shellenv csh`; "
                : "eval \"$(/usr/local/bin/brew shellenv 2>/dev/null)\"; "
        } else {
            brewPrefix = ""
        }
        if shell.hasSuffix("zsh") {
            return brewPrefix + "[ -f ~/.zshrc ] && source ~/.zshrc 2>/dev/null; "
        }
        if shell.hasSuffix("bash") {
            return brewPrefix + "[ -f ~/.bashrc ] && source ~/.bashrc 2>/dev/null; "
        }
        return brewPrefix
    }

    /// csh/tcsh accept -l only as their sole option; noninteractive commands
    /// use -c and still read the shell's normal rc files.
    nonisolated static func shellArguments(for shell: String, command: String) -> [String] {
        let isCShell = ["csh", "tcsh"].contains((shell as NSString).lastPathComponent)
        return (isCShell ? ["-c"] : ["-l", "-c"]) + [environmentPrelude(for: shell) + command]
    }

    /// Whether an interpreter is a shell rather than a language runtime.
    ///
    /// The list comes from `/etc/shells` at run time rather than a hardcoded set of
    /// names, so a user's non-standard login shell is recognized too. Compared by
    /// basename because a shebang may name the interpreter without a path.
    nonisolated static func isShellInterpreter(_ interpreter: String) -> Bool {
        let name = (interpreter as NSString).lastPathComponent
        return AvailableShells.load().contains { ($0 as NSString).lastPathComponent == name }
    }

    /// Wrap a value in single quotes so spaces/quotes in a path can't split the command.
    nonisolated static func singleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Decide which shell wraps the run, and what text that shell is handed, for a
    /// task backed by a script file or a staged inline script.
    ///
    /// The distinction that matters: a shebang names an **interpreter**, which is not
    /// necessarily a **shell**. `runProcess` invokes a wrapping shell, so
    /// we keep the user's shell as the wrapper, preserving rc files,
    /// preRunCommand, environment and cwd, and `exec` the named interpreter
    /// against the file on disk.
    ///
    /// `exec` matters: it replaces the shell process instead of forking a child, so the
    /// interpreter inherits the same PID. Timeout (SIGTERM→SIGKILL), cancellation and
    /// `ProcessReconciler`'s orphan adoption all act on the process actually doing the
    /// work, not on an idle shell wrapper.
    ///
    /// Pure function so it can be tested without SwiftData — see ScriptExecutorTests.
    nonisolated static func resolveFileExecution(
        fileContent: String,
        filePath: String,
        uiShell: String
    ) -> (shell: String, body: String) {
        if let firstLine = fileContent.components(separatedBy: .newlines).first,
           firstLine.hasPrefix("#!") {
            let words = firstLine.dropFirst(2).split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if words.count == 2, words[0] == "/usr/bin/env" {
                // Preserve env itself so assignments and -u/-i take effect.
                // -S owns the remaining string, including its quotes. Do not
                // split it twice or a quoted value containing spaces is lost.
                let remainder = String(words[1])
                let arguments: [String]
                if let split = remainder.range(of: #"(?:^|\s)-S\s+"#, options: .regularExpression) {
                    arguments = remainder[..<split.lowerBound].split(whereSeparator: { $0.isWhitespace }).map(String.init)
                        + ["-S", String(remainder[split.upperBound...])]
                } else {
                    arguments = remainder.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                }
                let command = (["/usr/bin/env"] + arguments + [filePath])
                    .map(singleQuoted).joined(separator: " ")
                return (uiShell, "exec \(command)")
            }
        }
        guard let invocation = parseShebangInvocation(from: fileContent) else {
            // No usable shebang: fall back to the shell picked in the UI, as before.
            return (uiShell, fileContent)
        }
        let interpreter = invocation.executable
        // Execute every shebang-backed file by path, including shell scripts. Pasting a
        // shell file's contents into `<shell> -c` loses its script identity: `$0` becomes
        // the shell name and `BASH_SOURCE[0]` may be unset (and fatal under `set -u`).
        // Invoking the interpreter with the file path preserves those semantics while the
        // UI-selected wrapper still applies its environment prelude and pre-run command.
        let command = ([interpreter] + invocation.arguments + [filePath])
            .map(singleQuoted)
            .joined(separator: " ")
        return (uiShell, "exec \(command)")
    }

    /// Check if a string contains meaningful printable content (not just whitespace).
    /// Pure string math with no actor state, so `NotificationTemplate` can pick
    /// the same output stream off the main actor.
    nonisolated static func hasMeaningfulContent(_ text: String) -> Bool {
        text.contains(where: { !$0.isWhitespace && !$0.isNewline && ($0.asciiValue.map({ $0 >= 32 }) ?? true) })
    }

    private struct ProcessResult: Sendable {
        let stdout: String
        let stderr: String
        let exitCode: Int?
        let status: ExecutionStatus
        var outputGeneration: Int = 0
    }

    private func runProcess(
        shell: String,
        script: String,
        workingDirectory: String?,
        environmentVariables: [String: String]?,
        timeoutSeconds: Int,
        taskId: UUID,
        logId: UUID,
        ignoreExitCode: Bool = false,
        logFileWriter: LogFileWriter? = nil,
        captureLimitBytes: Int? = nil
    ) async -> ProcessResult {
        // Use login shell (-l) for .zprofile, then source .zshrc/.bashrc
        // for user environment variables without full interactive mode
        // (which would load oh-my-zsh etc. and slow down execution).
        //
        return await runProcessCore(
            executableURL: URL(fileURLWithPath: shell),
            arguments: Self.shellArguments(for: shell, command: script),
            workingDirectory: workingDirectory,
            environmentVariables: environmentVariables,
            timeoutSeconds: timeoutSeconds,
            taskId: taskId,
            logId: logId,
            ignoreExitCode: ignoreExitCode,
            logFileWriter: logFileWriter,
            captureLimitBytes: captureLimitBytes
        )
    }

    /// Lower-level process runner. Handles live output streaming, timeout
    /// (SIGTERM/SIGKILL), cancellation registration, and the bounded-task
    /// semaphore.
    private func runProcessCore(
        executableURL: URL,
        arguments: [String],
        workingDirectory: String?,
        environmentVariables: [String: String]?,
        timeoutSeconds: Int,
        taskId: UUID,
        logId: UUID,
        ignoreExitCode: Bool = false,
        logFileWriter: LogFileWriter? = nil,
        captureLimitBytes: Int? = nil
    ) async -> ProcessResult {
        let isUnlimited = timeoutSeconds <= 0
        let control = executionControls[taskId] ?? ExecutionControl()
        let semaphore = executionSemaphore
        let outputBuffer = PipeOutputBuffer(
            maximumBytes: captureLimitBytes ?? ExecutionLog.maxOutputSize,
            fileWriter: logFileWriter, batcher: LiveOutputManager.shared.outputBuffer(for: taskId)
        )
        executionOutputs[taskId] = outputBuffer
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { logFileWriter?.close() }
                // Wait off the main actor, with a cancellable queueing period.
                if !isUnlimited {
                    while semaphore.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                        if control.stopReason != nil {
                            continuation.resume(returning: ProcessResult(
                                stdout: "", stderr: "", exitCode: nil, status: .cancelled))
                            return
                        }
                    }
                }
                defer { if !isUnlimited { semaphore.signal() } }
                guard control.stopReason == nil else {
                    continuation.resume(returning: ProcessResult(
                        stdout: "", stderr: "", exitCode: nil, status: .cancelled))
                    return
                }

                let process = Process()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.executableURL = executableURL
                process.arguments = arguments
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                if let dir = workingDirectory, !dir.isEmpty {
                    process.currentDirectoryURL = URL(fileURLWithPath: dir)
                }
                if let envVars = environmentVariables {
                    process.environment = ProcessInfo.processInfo.environment.merging(envVars) { _, new in new }
                }
                let scanner = NotificationDirectiveScanner()
                let gate = DirectiveNotificationGate()
                let fireDirective: @Sendable (NotificationDirective) -> Void = { directive in
                    DispatchQueue.main.async {
                        guard gate.count < DirectiveNotificationGate.maxPerRun,
                              UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true else { return }
                        gate.count += 1
                        NotificationManager.shared.sendNotification(title: directive.title, body: directive.body ?? "")
                    }
                }
                func consume(_ data: Data, stdout: Bool) {
                    if stdout {
                        let (bytes, directives) = scanner.feed(data)
                        directives.forEach(fireDirective)
                        outputBuffer.appendStdout(bytes)
                    } else {
                        outputBuffer.appendStderr(data)
                    }
                }

                do { try process.run() } catch {
                    let message = "Failed to start process: \(error.localizedDescription)"
                    outputBuffer.appendStderr(Data(message.utf8))
                    logFileWriter?.close()
                    let snapshot = outputBuffer.read()
                    let result = ProcessResult(
                        stdout: "", stderr: message, exitCode: nil,
                        status: control.stopReason ?? .failure, outputGeneration: snapshot.generation
                    )
                    continuation.resume(returning: result)
                    return
                }
                // Foundation creates the child in its own group on macOS.
                // Only signal a group whose ID belongs to this execution.
                let pid = process.processIdentifier
                let ownsGroup = getpgid(pid) == pid
                let capturedStart = ProcessReconciler.startTime(pid: pid)
                // Output can be drained immediately. Publish it after the
                // recovery metadata has been written on the main actor.
                Task { @MainActor in
                    if self.activeLogs[taskId]?.id == logId {
                        self.runningProcesses[taskId] = process
                        self.persistRunningPID(logId: logId, pid: pid, startTime: capturedStart)
                        LiveOutputManager.shared.processRegistered(taskId: taskId)
                    }
                }
                func signalTree(_ signal: Int32) {
                    if ownsGroup { kill(-pid, signal) }
                    if process.isRunning { kill(pid, signal) }
                }

                // One worker reads both pipes without blocking. A descendant that
                // inherits a pipe cannot pin readDataToEndOfFile indefinitely.
                let handles = [stdoutPipe.fileHandleForReading, stderrPipe.fileHandleForReading]
                for handle in handles {
                    let fd = handle.fileDescriptor
                    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                }
                defer { handles.forEach { try? $0.close() } }
                var eof = [false, false]
                var bytes = [UInt8](repeating: 0, count: 16 * 1024)
                let started = ProcessInfo.processInfo.systemUptime
                var stoppingAt: TimeInterval?
                var exitedAt: TimeInterval?
                var sentKill = false
                while true {
                    for index in 0..<2 where !eof[index] {
                        // Bound each pass so a noisy stream cannot starve stop/deadline checks.
                        for _ in 0..<16 {
                            let count = read(handles[index].fileDescriptor, &bytes, bytes.count)
                            if count > 0 {
                                consume(Data(bytes.prefix(count)), stdout: index == 0)
                            } else {
                                if count == 0 || (errno != EAGAIN && errno != EINTR) { eof[index] = true }
                                break
                            }
                        }
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    let running = process.isRunning
                    if !running && exitedAt == nil { exitedAt = now }
                    if !running && eof.allSatisfy({ $0 }) && control.stopReason == nil { break }
                    if !isUnlimited && now - started >= Double(timeoutSeconds) {
                        control.requestStop(.timeout)
                    }
                    // A shell may exit leaving background children holding its pipes.
                    // Give trailing output a bounded grace period, then clean them up.
                    let drainExpired = exitedAt.map { now - $0 >= 3 } ?? false
                    if stoppingAt == nil && (control.stopReason != nil || drainExpired) {
                        stoppingAt = now
                        signalTree(SIGTERM)
                    }
                    if let stoppingAt, now - stoppingAt >= 3 && !sentKill {
                        signalTree(SIGKILL)
                        sentKill = true
                    }
                    if !running, let stoppingAt {
                        let groupAlive = ownsGroup && kill(-pid, 0) == 0
                        if eof.allSatisfy({ $0 }) && (!groupAlive || sentKill) { break }
                        if now - stoppingAt >= 3.5 { break }
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                }
                process.waitUntilExit()
                let (tail, directives) = scanner.flush()
                directives.forEach(fireDirective)
                outputBuffer.appendStdout(tail)
                logFileWriter?.close()
                let snapshot = outputBuffer.read()
                let exitCode = Int(process.terminationStatus)
                let status = control.stopReason ?? (
                    process.terminationReason == .exit && (exitCode == 0 || ignoreExitCode)
                        ? ExecutionStatus.success : .failure)
                let result = ProcessResult(
                    stdout: cleanTerminalOutput(decodeProcessOutput(snapshot.stdout)),
                    stderr: cleanTerminalOutput(decodeProcessOutput(snapshot.stderr)),
                    exitCode: exitCode, status: status, outputGeneration: snapshot.generation)
                continuation.resume(returning: result)
            }
        }
    }
}
