import SwiftUI
import SwiftData
import TaskTickCore

enum TaskKindFilter: String, CaseIterable {
    case all
    case scheduled
    case manual
    case background

    var label: String {
        switch self {
        case .all: L10n.tr("task.filter.all")
        case .manual: L10n.tr("task.mode.manual")
        case .scheduled: L10n.tr("task.mode.scheduled")
        case .background: L10n.tr("task.mode.background")
        }
    }

    var systemImage: String {
        switch self {
        case .all: "tray.full"
        case .manual: "hand.tap"
        case .scheduled: "calendar.badge.clock"
        case .background: "terminal.fill"
        }
    }

    func includes(_ task: ScheduledTask, search: String = "") -> Bool {
        guard search.isEmpty || task.name.localizedCaseInsensitiveContains(search) else { return false }
        return switch self {
        case .all: true
        case .scheduled: !task.isBackgroundService && !task.isManualOnly
        case .manual: !task.isBackgroundService && task.isManualOnly
        case .background: task.isBackgroundService
        }
    }
}

struct TaskListView: View {
    @ObservedObject private var executor = ScriptExecutor.shared
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Query(sort: \ScheduledTask.createdAt, order: .reverse) private var tasks: [ScheduledTask]
    @Binding var selectedTask: ScheduledTask?
    @Binding var sortOptionRaw: String
    @Binding var kindFilter: TaskKindFilter
    @Binding var searchText: String
    @State private var taskToDelete: ScheduledTask?
    @State private var showingDeleteAlert = false
    @State private var taskToClearLogs: ScheduledTask?
    @State private var showingClearLogsAlert = false
    @StateObject private var scheduler = TaskScheduler.shared

    var filteredTasks: [ScheduledTask] {
        let filtered = tasks.filter { kindFilter.includes($0, search: searchText) }
        let option = TaskSortOption(rawValue: sortOptionRaw) ?? .lastRunDesc
        return option.sort(filtered)
    }

    var body: some View {
        let visibleTasks = filteredTasks
        VStack(spacing: 0) {
            // All task kinds share one list. This menu is an optional filter,
            // not a separate navigation state, so scheduled and background
            // work remain visible and sortable together by default.
            HStack(spacing: 8) {
                Picker(L10n.tr("task.mode"), selection: $kindFilter) {
                    ForEach(TaskKindFilter.allCases, id: \.self) { filter in
                        Label(filter.label, systemImage: filter.systemImage)
                            .tag(filter)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 0)
                sortMenu
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if visibleTasks.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: searchText.isEmpty ? "checklist" : "magnifyingglass")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    if !searchText.isEmpty {
                        Text(L10n.tr("task.search.empty")).font(.headline)
                        Button(L10n.tr("task.search.clear")) { searchText = "" }
                    } else if kindFilter != .all && !tasks.isEmpty {
                        Text(L10n.tr("task.filter.empty")).font(.headline)
                        Button(L10n.tr("task.filter.show_all")) { kindFilter = .all }
                    } else {
                        Text(L10n.tr("task.empty.title")).font(.headline)
                        Text(L10n.tr("task.empty.description"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                List(selection: $selectedTask) {
                    ForEach(visibleTasks) { task in
                        taskRow(task)
                    }
                }
                .listStyle(.sidebar)
                .alert(L10n.tr("clear_logs.title"), isPresented: $showingClearLogsAlert) {
                    Button(L10n.tr("clear_logs.cancel"), role: .cancel) {}
                    Button(L10n.tr("clear_logs.confirm"), role: .destructive) {
                        if let task = taskToClearLogs {
                            do {
                                try ScriptExecutor.shared.clearLogs(for: task, in: modelContext)
                            } catch {
                                presentErrorAlert(titleKey: "clear_logs.failed.title",
                                                  messageKey: "clear_logs.failed.message", error: error)
                            }
                        }
                    }
                } message: {
                    Text(L10n.tr(taskToClearLogs.map { !$0.isManualOnly && !$0.isBackgroundService } == true
                                 ? "clear_logs.scheduled.message" : "clear_logs.message",
                                 taskToClearLogs?.name ?? ""))
                }
                .alert(L10n.tr("delete.title"), isPresented: $showingDeleteAlert) {
                    Button(L10n.tr("delete.cancel"), role: .cancel) {}
                    Button(L10n.tr("delete.confirm"), role: .destructive) {
                        if let task = taskToDelete {
                            let deletedName = task.name
                            let deletedTaskID = task.id
                            let deletedLogPath = task.serviceLogPath
                            let deletedRotationCount = task.serviceLogRotationCount
                            let deletedExecutionFilePaths = task.executionLogs.compactMap(\.outputFilePath)
                            if selectedTask == task { selectedTask = nil }
                            ScriptExecutor.shared.cancel(taskId: task.id)
                            modelContext.delete(task)
                            do {
                                try modelContext.save()
                                LogFileWriter.deleteFile(
                                    for: deletedName,
                                    taskId: deletedTaskID,
                                    path: deletedLogPath,
                                    rotationCount: deletedRotationCount,
                                    executionFilePaths: deletedExecutionFilePaths
                                )
                            } catch {
                                presentErrorAlert(titleKey: "error.delete_failed.title",
                                                  messageKey: "error.delete_failed.message",
                                                  error: error)
                            }
                        }
                    }
                } message: {
                    Text(L10n.tr("delete.message", taskToDelete?.name ?? ""))
                }
                .onChange(of: selectedTask) { _, newTask in
                    if let task = newTask {
                        withAnimation {
                            proxy.scrollTo(task.id, anchor: .center)
                        }
                    }
                }
                } // ScrollViewReader
            }
        }
        .searchable(text: $searchText, prompt: Text(L10n.tr("task.search.prompt")))
        .onChange(of: selectedTask.map { selected in
            kindFilter.includes(selected, search: searchText)
        }, initial: true) { _, isVisible in
            if isVisible == false { selectedTask = nil }
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker(L10n.tr("task.sort.created"), selection: $sortOptionRaw) {
                Text(L10n.tr("task.sort.descending")).tag(TaskSortOption.createdDesc.rawValue)
                Text(L10n.tr("task.sort.ascending")).tag(TaskSortOption.createdAsc.rawValue)
            }
            .pickerStyle(.inline)
            Picker(L10n.tr("task.sort.last_run"), selection: $sortOptionRaw) {
                Text(L10n.tr("task.sort.descending")).tag(TaskSortOption.lastRunDesc.rawValue)
                Text(L10n.tr("task.sort.ascending")).tag(TaskSortOption.lastRunAsc.rawValue)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .pointerCursor()
    }

    @ViewBuilder
    private func taskRow(_ task: ScheduledTask) -> some View {
        TaskListRow(
            task: task,
            isRunning: scheduler.runningTaskIDs.contains(task.id),
            isSelected: selectedTask == task
        )
        .tag(task)
        .id(task.id)
        .pointerCursor()
        .contextMenu {
            Button(L10n.tr("task.detail.edit"), systemImage: "pencil") {
                if EditorState.shared.openEdit(task) { openWindow(id: "editor") }
            }
            if scheduler.runningTaskIDs.contains(task.id) || executor.serviceRestartDates[task.id] != nil {
                Button(L10n.tr("task.detail.stop"), systemImage: "stop.fill") {
                    ScriptExecutor.shared.cancel(taskId: task.id)
                    ActionToast.notify(.stopped(taskName: task.name), wantsBanner: task.notifyOnAction)
                }
            } else {
                Button(L10n.tr("task.detail.run"), systemImage: "play.fill") {
                    Task {
                        _ = await ScriptExecutor.shared.execute(task: task, modelContext: modelContext)
                    }
                    ActionToast.notify(.started(taskName: task.name), wantsBanner: task.notifyOnAction)
                }
            }
            if task.isBackgroundService {
                ServiceAutoStartToggle(task: task)
            } else {
                Button(task.isEnabled ? L10n.tr("task.detail.disable") : L10n.tr("task.detail.enable"),
                   systemImage: task.isEnabled ? "pause.circle" : "play.circle") {
                    toggleTaskEnabled(task, context: modelContext)
                }
            }
            Divider()
            Button(L10n.tr("task.duplicate"), systemImage: "doc.on.doc") {
                duplicateTask(task, in: modelContext)
            }
            if let filePath = task.scriptFilePath, !filePath.isEmpty {
                Button(L10n.tr("task.reveal_script"), systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: filePath)])
                }
                .disabled(!FileManager.default.fileExists(atPath: filePath))
            }
            Divider()
            Button(L10n.tr("clear_logs.title"), systemImage: "trash.circle") {
                taskToClearLogs = task
                showingClearLogsAlert = true
            }
            Button(L10n.tr("task.detail.delete"), systemImage: "trash", role: .destructive) {
                taskToDelete = task
                showingDeleteAlert = true
            }
        }
    }
}

@MainActor
func duplicateTask(_ task: ScheduledTask, in modelContext: ModelContext) {
    let copy = ScheduledTask(
        name: L10n.tr("task.duplicate.name", task.name),
        scriptBody: task.scriptBody,
        shell: task.shell,
        scheduledDate: task.scheduledDate,
        repeatType: task.repeatType,
        endRepeatType: task.endRepeatType,
        endRepeatDate: task.endRepeatDate,
        endRepeatCount: task.endRepeatCount,
        isEnabled: false,
        workingDirectory: task.workingDirectory,
        timeoutSeconds: task.timeoutSeconds,
        notifyOnSuccess: task.notifyOnSuccess,
        notifyOnFailure: task.notifyOnFailure
    )
    copy.scriptFilePath = task.scriptFilePath
    copy.scheduleType = task.scheduleType
    copy.cronExpression = task.cronExpression
    copy.intervalSeconds = task.intervalSeconds
    copy.jitterSeconds = task.jitterSeconds
    copy.preRunCommand = task.preRunCommand
    copy.customIntervalValue = task.customIntervalValue
    copy.customIntervalUnit = task.customIntervalUnit
    copy.additionalTimesJSON = task.additionalTimesJSON
    copy.timeZoneIdentifier = task.timeZoneIdentifier
    copy.scheduleAnchorTimeZoneIdentifier = task.scheduleAnchorTimeZoneIdentifier
    copy.hasDate = task.hasDate
    copy.hasTime = task.hasTime
    copy.environmentVariablesJSON = task.environmentVariablesJSON
    copy.runMissedExecution = task.runMissedExecution
    copy.runOnLaunch = task.runOnLaunch
    copy.notifyOnAction = task.notifyOnAction
    copy.notifyOnlyWhenOutput = task.notifyOnlyWhenOutput
    copy.notificationTemplateEnabled = task.notificationTemplateEnabled
    copy.notificationTemplate = task.notificationTemplate
    copy.strongReminder = task.strongReminder
    copy.ignoreExitCode = task.ignoreExitCode
    copy.isManualOnly = task.isManualOnly
    copy.isBackgroundService = task.isBackgroundService
    copy.serviceAutoStart = task.serviceAutoStart
    copy.serviceRestartPolicyRaw = task.serviceRestartPolicyRaw
    copy.serviceRestartDelaySeconds = task.serviceRestartDelaySeconds
    copy.serviceLogEnabled = task.serviceLogEnabled
    // A duplicate must not write into the original service's custom log.
    copy.serviceLogPath = nil
    copy.serviceLogMaxSizeMB = task.serviceLogMaxSizeMB
    copy.serviceLogRotationCount = task.serviceLogRotationCount
    modelContext.insert(copy)
    do {
        try modelContext.save()
        TaskSelectionState.shared.selectedTask = copy
    } catch {
        modelContext.delete(copy)
        presentErrorAlert(titleKey: "error.save_failed.title",
                          messageKey: "error.save_failed.message",
                          error: error)
    }
}

struct TaskListRow: View {
    @ObservedObject private var executor = ScriptExecutor.shared
    @Query private var recentLogs: [ExecutionLog]
    let task: ScheduledTask
    let isRunning: Bool
    /// `List(selection:)` paints the selected row in the system accent
    /// colour. We deliberately do NOT flip the status dot to white when
    /// selected — keeping the semantic colour (green=enabled, blue=running)
    /// preserves the at-a-glance meaning that the inverse-colour variant
    /// destroyed. The dot reads fine against the accent background.
    let isSelected: Bool

    init(task: ScheduledTask, isRunning: Bool, isSelected: Bool) {
        self.task = task
        self.isRunning = isRunning
        self.isSelected = isSelected
        _recentLogs = Query(ExecutionLog.history(for: task.id, limit: 1))
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    /// Only reachable for enabled tasks that have never run — disabled tasks
    /// short-circuit to the pause icon before the dot branch.
    private var statusDotFill: Color { .green }

    private var isWaitingForRestart: Bool {
        task.isBackgroundService && executor.serviceRestartDates[task.id] != nil
    }

    /// Tooltip for the status indicator. The icons carry a lot of meaning for
    /// something this small, so spell it out on hover: running / disabled /
    /// last execution's outcome / enabled-but-never-run.
    private var statusHelpText: String {
        if isWaitingForRestart { return L10n.tr("service.waiting_restart") }
        if isRunning { return ExecutionStatus.running.displayName }
        if task.isBackgroundService { return L10n.tr("service.stopped") }
        if !task.isEnabled { return L10n.tr("task.status.disabled") }
        if let status = latestExecutionStatus {
            return L10n.tr("task.status.last_run", status.displayName)
        }
        return L10n.tr("task.status.enabled")
    }

    /// The most recent completed or in-progress execution's status, derived
    /// from the task's execution logs. `nil` when the task has never run.
    private var latestExecutionStatus: ExecutionStatus? {
        recentLogs.first { $0.modelContext != nil }?.status
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Status indicator: the latest execution's icon, same family and
            // colours as the "最近执行" list (issue #44). Disabled tasks show
            // a uniform grey pause icon instead — "this won't fire on its own"
            // is the more useful signal there, and identical icons let the
            // disabled rows be picked out at a glance. A disabled task can
            // still be run manually, so `isRunning` wins over both.
            ZStack {
                if isWaitingForRestart {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.orange)
                } else if let status = isRunning ? .running : (task.isEnabled && !task.isBackgroundService ? latestExecutionStatus : nil) {
                    Image(systemName: status.iconName)
                        .font(.system(size: 13))
                        .scaleEffect(status.iconScale)
                        .foregroundStyle(status.color)
                } else if task.isBackgroundService || !task.isEnabled {
                    Image(systemName: task.isBackgroundService ? "stop.circle.fill" : "pause.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.gray)
                } else {
                    Circle()
                        .fill(statusDotFill)
                        .frame(width: 10, height: 10)
                }
            }
            // Height is the measured line height of `.body` (16pt) so the icon
            // centres on the title rather than on the whole two-line block.
            // The extra 2pt is optical compensation: geometric centring reads
            // as "too high" against all-lowercase Latin names, whose x-height
            // sits lower than CJK glyphs of the same line height.
            .frame(width: 18, height: 16)
            .padding(.top, 2)
            // `contentShape` so the tooltip covers the whole 18pt slot, not
            // just the glyph's own pixels — a 15pt icon is a small target.
            .contentShape(Rectangle())
            .accessibilityLabel(statusHelpText)
            .help(statusHelpText)

            VStack(alignment: .leading, spacing: 3) {
                Text(task.name)
                    .font(.system(.body, weight: .medium))
                    .foregroundStyle(task.isBackgroundService || task.isEnabled ? .primary : .secondary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    if task.isBackgroundService {
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 9))
                        Text(L10n.tr("schedule.background_service"))
                            .font(.caption2)
                    } else if task.isManualOnly {
                        Image(systemName: "hand.tap")
                            .font(.system(size: 9))
                        Text(L10n.tr("schedule.manual_only"))
                            .font(.caption2)
                    } else {
                        Image(systemName: "repeat")
                            .font(.system(size: 9))
                        Text(task.repeatDisplayName)
                            .font(.caption2)
                    }

                    Text("·")
                        .font(.caption2)
                    // Prefer "last run" since that's the dynamic signal users
                    // care about (when did this thing last fire?). Fall back
                    // to createdAt only for tasks that have never run yet.
                    // TimelineView ticks every 60s so the relative label
                    // doesn't freeze at "just-fired" forever. Short-circuit
                    // diffs under 60s to "just now" because zh-Hans .short
                    // formatter quantizes |diff|<1s to "0秒后" (a future-tense
                    // string for a past event), which reads as a bug.
                    TimelineView(.periodic(from: .now, by: 60)) { ctx in
                        let d = task.lastRunAt ?? task.createdAt
                        let diff = ctx.date.timeIntervalSince(d)
                        let relative = diff >= 0 && diff < 60
                            ? L10n.tr("time.just_now")
                            : Self.relativeFormatter.localizedString(for: d, relativeTo: ctx.date)
                        Text(L10n.tr(task.lastRunAt == nil ? "task.created_relative" : "task.status.last_run", relative))
                            .lineLimit(1)
                    }
                    .font(.caption2)

                }
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 0)

            if isRunning && !task.isBackgroundService {
                ProgressView()
                    .controlSize(.mini)
                    // Same first-line alignment as the status icon, now that
                    // the row stack is top-aligned.
                    .frame(height: 16)
                    .padding(.top, 2)
                    // Force white on the selected row — without an explicit
                    // tint the spinner stays accent-coloured and disappears
                    // into the selection background.
                    .tint(isSelected ? Color.white : Color.accentColor)
            }
        }
        .padding(.vertical, 3)
        // List paints its selection highlight without a SwiftUI animation
        // transaction, but `Circle().fill(Color)` will use SwiftUI's default
        // colour-interpolation animation when the colour binding changes.
        // Result: the row background flashes blue instantly while the dot
        // slowly fades green→white. Disabling animation specifically for
        // `isSelected` changes brings them back into the same frame.
        .animation(nil, value: isSelected)
    }

}
