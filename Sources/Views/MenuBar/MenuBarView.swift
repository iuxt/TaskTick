import SwiftUI
import SwiftData
import TaskTickCore

enum MenuBarTaskSelection {
    static func manualTasks(from tasks: [ScheduledTask], limit: Int) -> [ScheduledTask] {
        Array(tasks.filter { TaskKindFilter.manual.includes($0) }
            .sorted { ($0.lastManualRunAt ?? $0.createdAt) > ($1.lastManualRunAt ?? $1.createdAt) }
            .prefix(limit))
    }

    static func backgroundTasks(
        from tasks: [ScheduledTask],
        limit: Int
    ) -> [ScheduledTask] {
        tasks
            // Keep disabled services visible in the menu bar. A background
            // service remains a useful launch target even when auto-start is
            // disabled, and MenuBarTaskRow already renders that state in gray.
            .filter(\.isBackgroundService)
            .sorted {
                // Most-recently-manually-run first; tasks that have never run
                // manually fall back to their creation time.
                ($0.lastManualRunAt ?? $0.createdAt) > ($1.lastManualRunAt ?? $1.createdAt)
            }
            .prefix(limit)
            .map { $0 }
    }
}

/// Content view displayed in the menu bar popover.
struct MenuBarView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Query(sort: \ScheduledTask.createdAt, order: .reverse) private var tasks: [ScheduledTask]
    @StateObject private var scheduler = TaskScheduler.shared

    // Bound the popover height even when all three sections have entries.
    private static let maxManual = 3
    private static let maxScheduled = 3
    private static let maxBackground = 5

    var manualTasks: [ScheduledTask] {
        MenuBarTaskSelection.manualTasks(from: tasks, limit: Self.maxManual)
    }

    var upcomingTasks: [ScheduledTask] {
        tasks
            .filter { $0.isEnabled && TaskKindFilter.scheduled.includes($0) && $0.nextRunAt != nil }
            .sorted { ($0.nextRunAt ?? .distantFuture) < ($1.nextRunAt ?? .distantFuture) }
            .prefix(Self.maxScheduled)
            .map { $0 }
    }

    var backgroundTasks: [ScheduledTask] {
        MenuBarTaskSelection.backgroundTasks(from: tasks, limit: Self.maxBackground)
    }

    @State private var isHoveringHeader = false

    var body: some View {
        VStack(spacing: 0) {
            // Header — clicking it opens the main window (issue #39: absorbs
            // the old footer "Open" item).
            Button(action: openMainWindow) {
                HStack {
                    Image(nsImage: scheduler.runningTaskIDs.isEmpty ? MenuBarIcon.idle : MenuBarIcon.running)
                        .renderingMode(.template)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(L10n.tr("app.name"))
                        .font(.headline)
                    Spacer()
                    Text("\(tasks.filter(\.isEnabled).count)/\(tasks.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(isHoveringHeader ? 0.05 : 0.00001))
                )
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .onHover { isHoveringHeader = $0 }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)

            Divider()

            // Task list
            if upcomingTasks.isEmpty && manualTasks.isEmpty && backgroundTasks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.largeTitle)
                        .foregroundStyle(.quaternary)
                    Text(L10n.tr("menubar.no_tasks"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                VStack(spacing: 2) {
                    taskSection("menubar.upcoming", tasks: upcomingTasks)
                    taskSection("task.mode.manual", tasks: manualTasks)
                    taskSection("task.mode.background", tasks: backgroundTasks)
                }
                .padding(8)
            }

            Divider()

            // Footer actions: no dividers, hover background
            // does the visual separation work, matching MenuBarTaskRow above.
            VStack(spacing: 2) {
                MenuBarFooterButton(title: L10n.tr("menubar.settings")) {
                    if let panel = NSApp.keyWindow as? NSPanel {
                        panel.orderOut(nil)
                    }
                    // In-scene context → use the sanctioned macOS 14+ action.
                    // The legacy `showSettingsWindow:` selector
                    // returns true here but never creates the window on macOS 14+.
                    NSApp.setActivationPolicy(.regular)
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }

                MenuBarFooterButton(title: L10n.tr("menubar.quit")) {
                    // Goes through applicationShouldTerminate, which shows the
                    // unified Quit / Hide / Cancel confirmation.
                    NSApp.terminate(nil)
                }
            }
            .padding(8)
        }
        .frame(width: 300)
        .onAppear {
            if !scheduler.isRunning {
                scheduler.configure(modelContext: modelContext)
                scheduler.start()
            }
        }
    }

    @ViewBuilder
    private func taskSection(_ title: String, tasks: [ScheduledTask]) -> some View {
        if !tasks.isEmpty {
            Text(L10n.tr(title))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.top, 4)
            ForEach(tasks) { task in
                MenuBarTaskRow(task: task, isRunning: scheduler.runningTaskIDs.contains(task.id))
            }
        }
    }

    private func openMainWindow() {
        if let panel = NSApp.keyWindow as? NSPanel {
            panel.orderOut(nil)
        }
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            for window in NSApp.windows where window.canBecomeMain && !(window is NSPanel) {
                window.makeKeyAndOrderFront(nil)
                break
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// Reusable footer row with hover background — same visual contract as
/// `MenuBarTaskRow` so the menu reads as one coherent list rather than
/// "task list" + "ruled command list".
struct MenuBarFooterButton<Trailing: View>: View {
    let title: String
    let action: () -> Void
    @ViewBuilder let trailing: () -> Trailing
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                Spacer()
                trailing()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(isHovering ? 0.05 : 0.00001))
            )
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .onHover { isHovering = $0 }
    }
}

extension MenuBarFooterButton where Trailing == EmptyView {
    init(title: String, action: @escaping () -> Void) {
        self.init(title: title, action: action, trailing: { EmptyView() })
    }
}

struct MenuBarTaskRow: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var executor = ScriptExecutor.shared
    let task: ScheduledTask
    let isRunning: Bool
    @State private var isHovering = false

    private var isWaitingForRestart: Bool {
        task.isBackgroundService && executor.serviceRestartDates[task.id] != nil
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(
                    isWaitingForRestart ? .orange : isRunning
                        ? .blue
                        : (task.isBackgroundService || !task.isEnabled ? .gray.opacity(0.4) : .green)
                )
                .frame(width: 8, height: 8)

            Text(task.name)
                .font(.system(.body, design: .default))
                .lineLimit(1)

            Spacer()

            if isRunning || isWaitingForRestart {
                if isHovering {
                    Button {
                        ScriptExecutor.shared.cancel(taskId: task.id)
                        ActionToast.notify(.stopped(taskName: task.name), wantsBanner: task.notifyOnAction)
                        ToastCenter.shared.stopped(L10n.tr("toast.task.stopped", task.name))
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                    .help(L10n.tr("task.detail.stop"))
                } else if isWaitingForRestart {
                    Text(L10n.tr("service.waiting_restart"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if task.isBackgroundService {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        // Resolve the start on every tick instead of capturing
                        // it when the popover opens. A supervised background
                        // service can restart while the popover remains open;
                        // its uptime must then reset to that latest launch.
                        if let startedAt = RunningDuration.startedAt(for: task) {
                            Text(RunningDuration.format(since: startedAt, now: context.date))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text(L10n.tr("status.running"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .help(L10n.tr("status.running"))
                } else {
                    ProgressView()
                        .controlSize(.mini)
                }
            } else if isHovering {
                Button {
                    let context = modelContext
                    Task {
                        _ = await ScriptExecutor.shared.execute(task: task, modelContext: context)
                    }
                    ActionToast.notify(.started(taskName: task.name), wantsBanner: task.notifyOnAction)
                    ToastCenter.shared.running(L10n.tr("toast.task.started", task.name))
                } label: {
                    Image(systemName: "play.fill")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
                .pointerCursor()
            } else if task.isManualOnly {
                Image(systemName: "play.circle")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if let nextRun = task.nextRunAt {
                Text(nextRun, style: .relative)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.primary.opacity(isHovering ? 0.05 : 0.00001))
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .onTapGesture {
            if isRunning || isWaitingForRestart {
                ScriptExecutor.shared.cancel(taskId: task.id)
                ActionToast.notify(.stopped(taskName: task.name), wantsBanner: task.notifyOnAction)
                ToastCenter.shared.stopped(L10n.tr("toast.task.stopped", task.name))
            } else {
                let context = modelContext
                Task {
                    _ = await ScriptExecutor.shared.execute(task: task, modelContext: context)
                }
                ActionToast.notify(.started(taskName: task.name), wantsBanner: task.notifyOnAction)
                ToastCenter.shared.running(L10n.tr("toast.task.started", task.name))
            }
        }
        .pointerCursor()
    }
}
