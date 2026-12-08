import SwiftUI
import SwiftData
import TaskTickCore

@main
struct TaskTickApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var scheduler = TaskScheduler.shared
    @StateObject private var executor = ScriptExecutor.shared
    @StateObject private var taskSelection = TaskSelectionState.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true
    @State private var showingCrontabImport = false
    @State private var showingRecoveryAlert = false

    /// Set to true when ModelContainer failed and app is running with in-memory fallback
    private(set) static var _needsRecovery = false

    init() {
        let container = Self._sharedModelContainer
        let scheduler = TaskScheduler.shared
        scheduler.configure(modelContext: container.mainContext)
        scheduler.start()

        let backup = DatabaseBackup.shared
        backup.configure(storeURL: Self._storeURL, modelContext: container.mainContext)
        if !Self._needsRecovery { backup.startScheduledBackups() }

        LogRetentionManager.shared.start(container: container)
    }

    var sharedModelContainer: ModelContainer { Self._sharedModelContainer }

    private static let _storeResolution = StoreMigration.resolveStore()
    static let _storeURL: URL = _storeResolution.url

    static let _sharedModelContainer: ModelContainer = {
        let schema = Schema([
            ScheduledTask.self,
            ExecutionLog.self,
        ])
        let storeURL = _storeURL

        // Flush any WAL left by previous versions into the main store and switch the
        // file to DELETE journal mode. Runs before ModelContainer opens so SQLite
        // will honor the mode change. Any crash/kill between here and the next launch
        // can no longer strand data in a -wal sidecar.
        if !_storeResolution.requiresRecovery { StoreHardener.hardenStore(at: storeURL) }

        let modelConfiguration = ModelConfiguration(
            schema: schema,
            url: storeURL,
            allowsSave: true
        )

        do {
            guard !_storeResolution.requiresRecovery else {
                throw CocoaError(.fileReadUnknown)
            }
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Do NOT overwrite the store from a backup here. An open failure can be
            // transient (file lock held by a zombie process, permission flap, etc)
            // and silently replacing the user's data with a days-old backup is the
            // exact failure mode this version is shipping to fix. Fall back to an
            // in-memory store, flag recovery mode, and let the user choose from
            // Settings → Backup whether to restore.
            NSLog("⚠️ ModelContainer failed: \(error). Falling back to in-memory; on-disk files left untouched at \(storeURL.path)")
            _needsRecovery = true
            let fallbackConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            do {
                return try ModelContainer(for: schema, configurations: [fallbackConfig])
            } catch {
                fatalError("Could not create even in-memory ModelContainer: \(error)")
            }
        }
    }()

    var body: some Scene {
        // Main window
        Window(L10n.tr("app.name"), id: "main") {
            MainWindowView(showingCrontabImport: $showingCrontabImport)
                .localized()
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    if !Self._needsRecovery { seedDefaultTask(context: sharedModelContainer.mainContext) }

                    if Self._needsRecovery {
                        showingRecoveryAlert = true
                    }
                }
                .alert(L10n.tr("recovery.title"), isPresented: $showingRecoveryAlert) {
                    Button(L10n.tr("recovery.open_settings")) {
                        openSettings()
                    }
                    Button(L10n.tr("recovery.open_folder")) {
                        NSWorkspace.shared.selectFile(Self._storeURL.path, inFileViewerRootedAtPath: Self._storeURL.deletingLastPathComponent().path)
                    }
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(L10n.tr("recovery.message"))
                }
        }
        .modelContainer(sharedModelContainer)
        .defaultSize(width: 960, height: 640)
        .commands {
            appCommands
        }

        // Menu bar
        MenuBarExtra(isInserted: $showMenuBarIcon) {
            MenuBarView()
                .modelContainer(sharedModelContainer)
                .localized()
        } label: {
            // MenuBarExtra ignores SwiftUI sizing modifiers (.imageScale,
            // .font(.system(size:)) — the system clamps status-item icons
            // to a fixed metric. The ONLY thing it honors is an NSImage
            // that already carries a SymbolConfiguration with explicit
            // pointSize. Wrapping via Image(nsImage:) is the workaround.
            // Trade-off: SwiftUI's `.symbolEffect` animation only runs on
            // Image(systemName:), so we lose the pulsing variant — the
            // running indicator is purely a different glyph (no animation,
            // matches the system pattern: battery icon also just changes
            // glyph between charging / discharging without animating).
            if scheduler.runningTaskIDs.isEmpty {
                Image(nsImage: Self.menuBarIdleSymbol())
            } else {
                // Same clock body, badge glyph only swaps from outline
                // checkmark to filled checkmark stamp. Apple's matched
                // metrics across `clock.badge.checkmark` /
                // `clock.badge.checkmark.fill` mean zero positional drift.
                Image(nsImage: Self.menuBarRunningSymbol())
            }
        }
        .menuBarExtraStyle(.window)

        // Settings
        Settings {
            SettingsView()
                .localized()
        }
        .modelContainer(sharedModelContainer)

        // Editor window
        Window(EditorState.shared.taskToEdit != nil ? L10n.tr("editor.title.edit") : L10n.tr("editor.title.new"), id: "editor") {
            TaskEditorView()
                .localized()
        }
        .modelContainer(sharedModelContainer)
        .defaultSize(width: 720, height: 560)
        .windowResizability(.contentSize)

        #if DEBUG
        // Dev-only: side-by-side preview of candidate Date & Time layouts.
        // Open via Window menu → "Schedule Layout Demo".
        Window("Schedule Layout Demo", id: "schedule-layout-demo") {
            ScheduleLayoutDemoView()
        }
        .defaultSize(width: 640, height: 800)
        #endif

        // Logs window
        Window(L10n.tr("log.title"), id: "logs") {
            LogListView()
                .localized()
        }
        .modelContainer(sharedModelContainer)
        .defaultSize(width: 860, height: 540)
    }


    private static let menuBarPointSize: CGFloat = 15

    /// Idle state: pristine SF Symbol, then re-anchored on a fixed canvas
    /// (see `anchoredOnCanvas`) so AppKit's status-item layout uses the
    /// canvas extent, not the visible-content bounding box.
    private static func menuBarIdleSymbol() -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: menuBarPointSize, weight: .medium)
        let raw = NSImage(systemSymbolName: "clock.badge.checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(config) ?? NSImage()
        return anchoredOnCanvas(raw, canvasSize: raw.size)
    }

    /// Running state: same `clock.badge.<X>` family as idle, ONLY the badge
    /// glyph in the bottom-right slot changes. Keeps the clock body
    /// untouched (matching idle pixel-for-pixel) so the menu bar icon
    /// doesn't drift — neither sideways nor vertically — on state change.
    /// `.checkmark.fill` swaps the outline checkmark for a filled-circle
    /// stamp, reading clearly as "active" while staying within Apple's
    /// matched glyph metrics.
    private static func menuBarRunningSymbol() -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: menuBarPointSize, weight: .medium)
        let raw = NSImage(systemSymbolName: "clock.badge.checkmark.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
            // Fallback if Apple ever drops this variant. `clock.badge.exclamationmark`
            // shares the same canvas metrics and gives a clear visual swap.
            ?? NSImage(systemSymbolName: "clock.badge.exclamationmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            ?? NSImage()
        return anchoredOnCanvas(raw, canvasSize: raw.size)
    }

    /// Pin the four corners of the canvas with near-invisible (alpha 1/100)
    /// pixels so AppKit treats the full canvas as the image's bounding box.
    /// Without this, status-item layout uses the visible-content bbox of
    /// each NSImage, which differs between checkmark (idle) and play.fill
    /// (running) badges — making the icon visibly drift sideways on state
    /// changes even when canvas sizes match.
    private static func anchoredOnCanvas(_ image: NSImage, canvasSize: NSSize) -> NSImage {
        let anchored = NSImage(size: canvasSize)
        anchored.lockFocus()
        NSColor(white: 0, alpha: 0.01).setFill()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        NSRect(x: canvasSize.width - 1, y: 0, width: 1, height: 1).fill()
        NSRect(x: 0, y: canvasSize.height - 1, width: 1, height: 1).fill()
        NSRect(x: canvasSize.width - 1, y: canvasSize.height - 1, width: 1, height: 1).fill()
        image.draw(in: NSRect(origin: .zero, size: image.size))
        anchored.unlockFocus()
        anchored.isTemplate = true
        return anchored
    }

    @CommandsBuilder
    private var appCommands: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(L10n.tr("command.about")) {
                NSApp.orderFrontStandardAboutPanel(options: [
                    .applicationName: L10n.tr("app.name"),
                    .applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? AppVersion.current,
                ])
            }
        }

        CommandGroup(replacing: .newItem) {
            Button(L10n.tr("command.new_task")) {
                EditorState.shared.openNew()
                openWindow(id: "editor")
            }
            .keyboardShortcut("n", modifiers: .command)

            Divider()

            Button(L10n.tr("command.import")) {
                let count = TaskExporter.importTasks(into: sharedModelContainer.mainContext)
                if count > 0 {
                    scheduler.rebuildSchedule()
                }
            }

            Button(L10n.tr("command.export")) {
                TaskExporter.exportTasks(from: sharedModelContainer.mainContext)
            }

            Divider()

            Button(L10n.tr("command.import_crontab")) {
                showingCrontabImport = true
            }
        }

        CommandMenu(L10n.tr("command.task_menu")) {
            Button(L10n.tr("command.run_selected")) {
                runSelectedTask()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(taskSelection.selectedTask == nil || selectedTaskCanStop)

            Button(L10n.tr("command.stop_task")) {
                stopSelectedTask()
            }
            .disabled(taskSelection.selectedTask == nil || !selectedTaskCanStop)

            Divider()

            Button(L10n.tr("command.toggle_enabled")) {
                guard let task = taskSelection.selectedTask else { return }
                toggleTaskEnabled(task, context: sharedModelContainer.mainContext)
            }
            .disabled(taskSelection.selectedTask == nil)

            Button(L10n.tr("command.delete_task")) {
                deleteSelectedTask()
            }
            .disabled(taskSelection.selectedTask == nil)
        }

        CommandGroup(after: .toolbar) {
            Button(L10n.tr("command.show_logs")) {
                openWindow(id: "logs")
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])

            Button(L10n.tr("command.refresh")) {
                scheduler.rebuildSchedule()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            #if DEBUG
            Divider()
            Button("Schedule Layout Demo") {
                openWindow(id: "schedule-layout-demo")
            }
            .keyboardShortcut("d", modifiers: [.command, .shift, .option])
            #endif
        }

        CommandGroup(replacing: .help) {
            Link(L10n.tr("command.github_home"), destination: URL(string: "https://github.com/iuxt")!)
            Link(L10n.tr("command.report_issue"), destination: URL(string: "https://github.com/iuxt/TaskTick/issues")!)
        }
    }

    private var selectedTaskCanStop: Bool {
        guard let id = taskSelection.selectedTask?.id else { return false }
        return scheduler.runningTaskIDs.contains(id) || executor.serviceRestartDates[id] != nil
    }

    private func runSelectedTask() {
        guard let task = taskSelection.selectedTask, !selectedTaskCanStop else { return }
        Task {
            _ = await ScriptExecutor.shared.execute(
                task: task,
                modelContext: sharedModelContainer.mainContext
            )
        }
        ActionToast.notify(.started(taskName: task.name), wantsBanner: task.notifyOnAction)
    }

    private func stopSelectedTask() {
        guard let task = taskSelection.selectedTask, selectedTaskCanStop else { return }
        ScriptExecutor.shared.cancel(taskId: task.id)
        ActionToast.notify(.stopped(taskName: task.name), wantsBanner: task.notifyOnAction)
    }

    private func deleteSelectedTask() {
        guard let task = taskSelection.selectedTask else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("delete.title")
        alert.informativeText = L10n.tr("delete.message", task.name)
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.tr("delete.cancel"))
        let deleteButton = alert.addButton(withTitle: L10n.tr("delete.confirm"))
        deleteButton.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        let name = task.name
        let id = task.id
        let logPath = task.serviceLogPath
        let rotations = task.serviceLogRotationCount
        let executionFilePaths = task.executionLogs.compactMap(\.outputFilePath)
        ScriptExecutor.shared.cancel(taskId: id)
        taskSelection.selectedTask = nil
        let context = sharedModelContainer.mainContext
        context.delete(task)
        do {
            try context.save()
            LogFileWriter.deleteFile(
                for: name,
                taskId: id,
                path: logPath,
                rotationCount: rotations,
                executionFilePaths: executionFilePaths
            )
            scheduler.rebuildSchedule()
        } catch {
            presentErrorAlert(
                titleKey: "error.delete_failed.title",
                messageKey: "error.delete_failed.message",
                error: error
            )
        }
    }

    private func seedDefaultTask(context: ModelContext) {
        let key = "hasSeededDefaultTask"
        guard !UserDefaults.standard.bool(forKey: key) else { return }

        let descriptor = FetchDescriptor<ScheduledTask>()
        let count = (try? context.fetchCount(descriptor)) ?? 0
        guard count == 0 else {
            UserDefaults.standard.set(true, forKey: key)
            return
        }

        let task = ScheduledTask(
            name: "Hello TaskTick",
            scriptBody: "echo \"Hello from TaskTick! 🎉\"\necho \"Current time: $(date)\"\necho \"Host: $(hostname)\"",
            shell: "/bin/zsh",
            scheduledDate: nil,
            repeatType: .never,
            endRepeatType: .never,
            isEnabled: true,
            notifyOnSuccess: false,
            notifyOnFailure: true
        )
        // The welcome task is an example the user can run explicitly. It must
        // never begin a noisy every-minute schedule merely because the app was
        // installed or relaunched.
        task.isManualOnly = true
        context.insert(task)
        // Only mark the seed as done if we actually persisted it, otherwise a transient
        // save failure would prevent the welcome task from ever appearing.
        do {
            try context.save()
            UserDefaults.standard.set(true, forKey: key)
            TaskScheduler.shared.rebuildSchedule()
        } catch {
            NSLog("⚠️ Seed default task save failed: \(error.localizedDescription)")
        }
    }
}
