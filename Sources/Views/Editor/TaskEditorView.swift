import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import TaskTickCore

enum ScriptSource: String, CaseIterable {
    case inline
    case file

    var label: String {
        switch self {
        case .inline: L10n.tr("editor.script.source.inline")
        case .file: L10n.tr("editor.script.source.file")
        }
    }
}

struct TaskEditorView: View {
    @Environment(\.modelContext) private var modelContext
    // Re-render translations without replacing the view (and losing its draft).
    @ObservedObject private var languageManager = LanguageManager.shared
    @ObservedObject private var editorState = EditorState.shared

    var task: ScheduledTask? { editorState.taskToEdit }

    // Basic
    @State private var name = ""
    @State private var isEnabled = true

    // Schedule
    @State private var isManualOnly = false
    @State private var isBackgroundService = false
    @State private var serviceAutoStart = true
    @State private var serviceRestartPolicy: ServiceRestartPolicy = .onFailure
    @State private var serviceRestartDelaySeconds = 3
    @State private var serviceLogEnabled = true
    @State private var serviceLogPath = ""
    @State private var serviceLogMaxSizeMB = 10
    @State private var serviceLogRotationCount = 5
    @State private var hasDate = true
    @State private var hasTime = true
    @State private var scheduledDate = Date()
    /// Extra fire times in addition to `scheduledDate`'s time. Each Date here
    /// is anchored to "today" — only the hour+minute matter; the day-of-week
    /// and date come from the schedule's recurrence at save / runtime.
    @State private var additionalTimes: [Date] = []
    @State private var repeatType: RepeatType = .daily
    /// Cron mode rides the legacy schedule channel (`scheduleType` +
    /// `cronExpression`) — TaskScheduler prefers it over the RepeatType system
    /// whenever `schedule == .cron`. See issue #38.
    @State private var useCron = false
    @State private var cronExpression = "*/5 * * * *"
    @State private var jitterSeconds = 0
    /// IANA identifier the schedule's wall-clock times are interpreted in;
    /// nil = follow the system time zone (issue #41).
    @State private var timeZoneID: String? = nil
    @State private var endRepeatType: EndRepeatType = .never
    @State private var endRepeatDate = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
    @State private var endRepeatCount = 10

    // Script
    @State private var shell = "/bin/zsh"
    @State private var scriptBody = ""
    @State private var scriptSource: ScriptSource = .inline
    @State private var scriptFilePath = ""
    @State private var scriptPreview: String?
    @State private var scriptPreviewTruncated = false
    @State private var preRunCommand = ""
    @State private var preRunEnabled = false
    @State private var workingDirectory = ""
    @State private var timeoutSeconds = 300

    // Custom repeat
    @State private var customIntervalValue = 1
    @State private var customIntervalUnit: CustomRepeatUnit = .day
    @State private var showingCustomRepeat = false

    // Missed execution
    @State private var runMissedExecution = false

    // Run on each app launch (issue #25)
    @State private var runOnLaunch = false

    // Notification
    @State private var notifyOnSuccess = true
    @State private var notifyOnFailure = true
    @State private var notifyOnAction = false
    @State private var notifyOnlyWhenOutput = false
    @State private var notificationTemplateEnabled = false
    @State private var notificationTemplate = ""
    @State private var strongReminder = false
    @State private var ignoreExitCode = false

    @State private var selectedTab = 0
    @State private var loadedTrigger = -1
    @State private var newTaskID = UUID()

    // Script validation
    @State private var isValidating = false
    @State private var validationResult: ScriptValidationResult?

    @State private var validationTask: Task<Void, Never>?
    @State private var initialDraft: Draft?

    private struct ScriptInput: Equatable {
        let source: ScriptSource
        let body, path, preRun, shell: String
    }

    private var scriptInput: ScriptInput {
        ScriptInput(source: scriptSource, body: scriptBody, path: scriptFilePath,
                    preRun: preRunCommand, shell: shell)
    }

    // Compare only editable values. Visiting another tab or validating a script
    // should never require a discard confirmation.
    private struct Draft: Equatable {
        let name: String
        let enabled: Bool
        let script: ScriptInput
        let schedule: TaskScheduleConfiguration
        let directory: String
        let timeout: Int
        let autoStart: Bool
        let restartPolicy: ServiceRestartPolicy
        let restartDelay: Int
        let logging: Bool
        let logPath: String
        let logSize, rotations: Int
        let onSuccess, onFailure, onAction, onlyWithOutput, useTemplate: Bool
        let template: String
        let reminder, ignoreExitCode: Bool
    }

    private var draft: Draft {
        Draft(name: name, enabled: isEnabled, script: scriptInput, schedule: scheduleConfiguration,
              directory: workingDirectory, timeout: timeoutSeconds, autoStart: serviceAutoStart,
              restartPolicy: serviceRestartPolicy, restartDelay: serviceRestartDelaySeconds,
              logging: serviceLogEnabled, logPath: serviceLogPath, logSize: serviceLogMaxSizeMB,
              rotations: serviceLogRotationCount, onSuccess: notifyOnSuccess, onFailure: notifyOnFailure,
              onAction: notifyOnAction, onlyWithOutput: notifyOnlyWhenOutput, useTemplate: notificationTemplateEnabled,
              template: notificationTemplate, reminder: strongReminder, ignoreExitCode: ignoreExitCode)
    }

    private var hasChanges: Bool { initialDraft.map { $0 != draft } ?? false }

    nonisolated static func hasCommand(_ body: String) -> Bool {
        body.split(whereSeparator: \.isNewline).contains { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            return !text.isEmpty && !text.hasPrefix("#")
        }
    }

    private var missingField: (tab: Int, prompt: String)? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (0, L10n.tr("editor.name.placeholder"))
        }
        switch scriptSource {
        case .inline where !Self.hasCommand(scriptBody):
            return (1, L10n.tr("editor.script.placeholder"))
        case .file where !fileExistsAtScriptPath:
            return (1, L10n.tr("editor.script.choose_file"))
        default: break
        }
        if !isManualOnly && useCron && (try? CronExpression(parsing: cronExpression)) == nil {
            return (2, L10n.tr("cron.cannot_compute"))
        }
        return nil
    }

    private var canSave: Bool { missingField == nil }

    /// Selection surface for the repeat picker: the 16 RepeatType cases plus
    /// the cron-expression mode, which lives outside the enum (model-side it
    /// maps to `scheduleType == "cron"`, keeping RepeatType's raw values
    /// untouched for data compatibility).
    private enum RepeatChoice: Hashable {
        case repeats(RepeatType)
        case cron
    }

    private enum TaskMode: Hashable {
        case scheduled, manual
    }

    private var taskMode: Binding<TaskMode> {
        Binding(
            get: { isManualOnly ? .manual : .scheduled },
            set: { mode in
                isManualOnly = mode == .manual
            }
        )
    }

    private var repeatChoice: Binding<RepeatChoice> {
        Binding(
            get: { useCron ? .cron : .repeats(repeatType) },
            set: { choice in
                switch choice {
                case .cron:
                    useCron = true
                case .repeats(let type):
                    useCron = false
                    repeatType = type
                }
            }
        )
    }

    @ViewBuilder
    var body: some View {
        if #available(macOS 15.0, *) {
            editorContent.dismissalConfirmationDialog(L10n.tr("editor.discard.title"), shouldPresent: hasChanges) {
                Button(L10n.tr("editor.discard"), role: .destructive) { closeWindow() }
                Button(L10n.tr("editor.cancel"), role: .cancel) {}
            }
        } else {
            editorContent
        }
    }

    private var editorContent: some View {
        TabView(selection: $selectedTab) {
            basicTab
                .tabItem { Label(L10n.tr("editor.tab.basic"), systemImage: "square.and.pencil") }
                .tag(0)

            scriptContentTab
                .tabItem { Label(L10n.tr("editor.tab.script"), systemImage: "terminal") }
                .tag(1)

            if isBackgroundService {
                scriptSettingsTab
                    .tabItem { Label(L10n.tr("service.lifecycle"), systemImage: "gearshape.2") }
                    .tag(2)
            } else {
                scheduleTab
                    .tabItem { Label(L10n.tr("editor.tab.schedule"), systemImage: "calendar.badge.clock") }
                    .tag(2)

                scriptSettingsTab
                    .tabItem { Label(L10n.tr("editor.tab.settings"), systemImage: "gearshape") }
                    .tag(3)
            }

            notificationTab
                .tabItem { Label(L10n.tr("editor.tab.notification"), systemImage: "bell") }
                .tag(isBackgroundService ? 3 : 4)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    if let missingField {
                        Button {
                            selectedTab = missingField.tab
                        } label: {
                            Label(missingField.prompt, systemImage: "arrow.up.forward.circle")
                        }
                        .buttonStyle(.link)
                        .lineLimit(2)
                    }
                    Spacer()
                    Button(L10n.tr("editor.cancel")) {
                        if editorState.confirmDiscard() { closeWindow() }
                    }
                    .keyboardShortcut(.cancelAction)
                    .pointerCursor()
                    Button(L10n.tr("editor.save")) {
                        save()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                    .pointerCursor()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
        }
        // Include the footer in the fixed content height. Each grouped form scrolls independently.
        .frame(width: 720, height: 570)
        .onAppear { loadTask() }
        .onChange(of: hasChanges) { _, dirty in
            editorState.hasUnsavedChanges = dirty
        }
        .onChange(of: scriptInput) { _, _ in resetValidation() }
        .onDisappear {
            resetValidation()
            if editorState.isPresented { editorState.close() }
        }
        .onChange(of: editorState.openTrigger) { _, _ in
            loadTask()
        }
        .task(id: scriptPreviewIdentity) {
            guard !scriptPreviewIdentity.isEmpty else {
                scriptPreview = nil
                scriptPreviewTruncated = false
                return
            }
            let path = scriptPreviewIdentity
            let result = await Task.detached(priority: .userInitiated) {
                PreviewFileReader.read(path: path)
            }.value
            guard !Task.isCancelled, path == scriptPreviewIdentity else { return }
            scriptPreview = result?.content
            scriptPreviewTruncated = result?.truncated ?? false
        }
    }

    // MARK: - Basic Tab

    private func summaryLink(_ label: String, icon: String, value: String, tab: Int) -> some View {
        Button {
            selectedTab = tab
        } label: {
            HStack {
                Label(L10n.tr(label), systemImage: icon)
                Spacer()
                Text(value)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var basicTab: some View {
        Form {
            if isBackgroundService {
                Section {
                    Label(L10n.tr("task.mode.background"), systemImage: "terminal.fill")
                        .font(.headline)
                } footer: {
                    Text(L10n.tr("task.mode.background.help"))
                }
            }

            Section(L10n.tr("editor.section.basic")) {
                TextField(L10n.tr("editor.name"), text: $name, prompt: Text(L10n.tr("editor.name.placeholder")))
                if isBackgroundService {
                    Toggle(L10n.tr("service.auto_start"), isOn: $serviceAutoStart)
                        .toggleStyle(.switch)
                        .help(L10n.tr("service.auto_start.help"))
                } else {
                    Toggle(L10n.tr("editor.enabled"), isOn: $isEnabled)
                }
            }

            Section {
                summaryLink("editor.tab.script", icon: "terminal",
                            value: scriptSource == .inline ? scriptSource.label :
                                (scriptFilePath.isEmpty ? L10n.tr("editor.script.no_file") : scriptFilePath),
                            tab: 1)
                if !isBackgroundService {
                    summaryLink("schedule.trigger_section", icon: isManualOnly ? "hand.tap" : "calendar.badge.clock",
                                value: L10n.tr(isManualOnly ? "task.mode.manual" : "task.mode.scheduled"), tab: 2)
                    if !isManualOnly && isEnabled, let next = previewNextRun() {
                        summaryLink("task.detail.next_run", icon: "clock.arrow.circlepath",
                                    value: next.formatted(date: .abbreviated, time: .standard), tab: 2)
                    }
                }
                summaryLink("editor.shell", icon: "gearshape", value: shell, tab: isBackgroundService ? 2 : 3)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Schedule Tab

    private var scheduleTab: some View {
        Form {
            Section {
                Picker(L10n.tr("task.mode"), selection: taskMode) {
                    Label(L10n.tr("task.mode.scheduled"), systemImage: "calendar.badge.clock")
                        .tag(TaskMode.scheduled)
                    Label(L10n.tr("task.mode.manual"), systemImage: "hand.tap")
                        .tag(TaskMode.manual)
                }
                .pickerStyle(.segmented)
            } header: {
                Text(L10n.tr("schedule.trigger_section"))
            } footer: {
                Text(isManualOnly ? L10n.tr("schedule.manual_only.help") : L10n.tr("task.mode.scheduled.help"))
            }

            if !isManualOnly {
            Section {
                Toggle(isOn: $runOnLaunch) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(L10n.tr("schedule.run_on_launch"), systemImage: "power")
                        Text(L10n.tr("schedule.run_on_launch.help"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(L10n.tr("schedule.launch_section"))
            }

            if !useCron {
            Section {
                HStack {
                    Label(L10n.tr("schedule.date"), systemImage: "calendar")
                    Spacer()
                    if hasDate {
                        DatePicker(L10n.tr("schedule.date"), selection: $scheduledDate, displayedComponents: .date)
                            .datePickerStyle(.stepperField)
                            .labelsHidden()
                    }
                    Toggle(L10n.tr("schedule.date"), isOn: $hasDate).labelsHidden()
                }

                HStack {
                    Label(L10n.tr("schedule.time"), systemImage: "clock")
                        .fixedSize()
                    if hasTime && repeatType.supportsAdditionalTimes {
                        // Day-aligned repeat → render the full chip-flow with
                        // main + extras + ⊕. Editing a time never reorders.
                        ChipFlow(spacing: 12, lineSpacing: 10, alignment: .trailing) {
                            DatePicker(L10n.tr("schedule.time"), selection: $scheduledDate, displayedComponents: .hourAndMinute)
                                .datePickerStyle(.stepperField)
                                .labelsHidden()

                            ForEach(Array(additionalTimes.enumerated()), id: \.offset) { index, _ in
                                DatePicker(
                                    "",
                                    selection: Binding(
                                        get: { additionalTimes[index] },
                                        set: { additionalTimes[index] = $0 }
                                    ),
                                    displayedComponents: .hourAndMinute
                                )
                                .datePickerStyle(.stepperField)
                                .labelsHidden()
                                .overlay(alignment: .topTrailing) {
                                    Button {
                                        additionalTimes.remove(at: index)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.white, Color.secondary)
                                            .imageScale(.small)
                                    }
                                    .buttonStyle(.plain)
                                    .help(L10n.tr("schedule.additional_time.remove"))
                                    .offset(x: 5, y: -5)
                                }
                            }

                            Button {
                                let anchor = additionalTimes.max() ?? scheduledDate
                                let next = Calendar.current.date(byAdding: .hour, value: 1, to: anchor) ?? anchor
                                additionalTimes.append(next)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 18, weight: .regular))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.tr("schedule.additional_time.add"))
                        }
                        .padding(.vertical, 4)
                    } else {
                        Spacer()
                        if hasTime {
                            DatePicker(L10n.tr("schedule.time"), selection: $scheduledDate, displayedComponents: .hourAndMinute)
                                .datePickerStyle(.stepperField)
                                .labelsHidden()
                        }
                    }
                    Toggle(L10n.tr("schedule.time"), isOn: $hasTime).labelsHidden()
                }

                TimeZonePickerRow(selection: $timeZoneID, onUserChange: timeZoneChanged)
            } header: {
                Text(L10n.tr("schedule.date_time"))
            } footer: {
                if hasTime && repeatType.supportsAdditionalTimes && !additionalTimes.isEmpty {
                    Text(L10n.tr("schedule.additional_time.help"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            }

            Section(L10n.tr("schedule.repeat_section")) {
                Picker(selection: repeatChoice) {
                    Text(RepeatType.never.displayName).tag(RepeatChoice.repeats(.never))
                    Divider()
                    ForEach(RepeatType.allCases.filter { $0 != .never && $0 != .custom }, id: \.self) { type in
                        Text(type.displayName).tag(RepeatChoice.repeats(type))
                    }
                    Divider()
                    Text(RepeatType.custom.displayName).tag(RepeatChoice.repeats(.custom))
                    Text(L10n.tr("schedule.repeat.cron")).tag(RepeatChoice.cron)
                } label: {
                    Label(L10n.tr("schedule.repeat"), systemImage: "repeat")
                }
                .onChange(of: repeatType) { _, newValue in
                    if newValue == .custom {
                        showingCustomRepeat = true
                    }
                }

                if useCron {
                    CronEditorView(expression: $cronExpression, timeZoneID: timeZoneID)
                    TimeZonePickerRow(selection: $timeZoneID, onUserChange: timeZoneChanged)
                }

                if !useCron && repeatType == .custom {
                    LabeledContent(L10n.tr("repeat.every")) {
                        HStack(spacing: 6) {
                            TextField("", value: $customIntervalValue, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 50)
                                .multilineTextAlignment(.center)
                            Picker("", selection: $customIntervalUnit) {
                                ForEach(CustomRepeatUnit.allCases, id: \.self) { unit in
                                    Text(unit.displayName).tag(unit)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 80)
                        }
                    }
                }

                if useCron || repeatType != .never {
                    Picker(selection: $endRepeatType) {
                        ForEach(EndRepeatType.allCases, id: \.self) { type in
                            Text(type.displayName).tag(type)
                        }
                    } label: {
                        Label(L10n.tr("schedule.end_repeat"), systemImage: "stop.circle")
                    }

                    if endRepeatType == .onDate {
                        DatePicker(L10n.tr("schedule.end_date"), selection: $endRepeatDate, displayedComponents: .date)
                    }

                    if endRepeatType == .afterCount {
                        LabeledContent(L10n.tr("schedule.end_count")) {
                            HStack(spacing: 6) {
                                TextField("", value: $endRepeatCount, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 60)
                                    .multilineTextAlignment(.trailing)
                                Text(L10n.tr("schedule.times"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Toggle(isOn: $runMissedExecution) {
                        Label(L10n.tr("schedule.run_missed"), systemImage: "clock.arrow.2.circlepath")
                    }

                    LabeledContent(L10n.tr("schedule.jitter")) {
                        HStack(spacing: 6) {
                            TextField("", value: $jitterSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                                .multilineTextAlignment(.trailing)
                            Text(L10n.tr("schedule.jitter.unit"))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if jitterSeconds > 0 {
                        Text(L10n.tr("schedule.jitter.help"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let nextDate = previewNextRun() {
                Section {
                    LabeledContent {
                        Text(nextDate.formatted(date: .abbreviated, time: .standard))
                            .foregroundStyle(.secondary)
                    } label: {
                        Label(L10n.tr("task.detail.next_run"), systemImage: "clock.arrow.circlepath")
                    }
                }
            }
            } // end !isManualOnly
        }
        .formStyle(.grouped)
        // Schedule DatePickers read wall-clock values in the task's zone —
        // "09:00" with tz Asia/Shanghai means 09:00 Shanghai (issue #41).
        .environment(\.timeZone, editorTimeZone)
    }

    // MARK: - Script Content Tab

    private var scriptContentTab: some View {
        Form {
            Section {
                Toggle(L10n.tr("editor.pre_run.enable"), isOn: $preRunEnabled)
                    .onChange(of: preRunEnabled) { _, on in
                        if !on { preRunCommand = "" }
                    }
                if preRunEnabled {
                    TextEditor(text: $preRunCommand)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 60)
                        .scrollContentBackground(.hidden)
                }
            } header: {
                Text(L10n.tr("editor.pre_run.section"))
            } footer: {
                Text(L10n.tr("editor.pre_run.hint"))
            }

            Section {
                Picker(L10n.tr("editor.script.source"), selection: $scriptSource) {
                    ForEach(ScriptSource.allCases, id: \.self) { source in
                        Text(source.label).tag(source)
                    }
                }
                .pickerStyle(.segmented)

                switch scriptSource {
                case .inline:
                    ScriptEditorView(scriptBody: $scriptBody)
                case .file:
                    HStack {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                        // Typed as well as picked: pasting a path is often
                        // faster than navigating the open panel to it.
                        TextField(L10n.tr("editor.script.path_placeholder"),
                                  text: $scriptFilePath)
                            .textFieldStyle(.plain)
                            .font(.system(.body, design: .monospaced))
                            .onSubmit { scriptFilePath = Self.normalizePath(scriptFilePath) }
                        Button(L10n.tr("editor.script.choose_file")) {
                            chooseFile()
                        }
                        .pointerCursor()
                    }

                    if !scriptFilePath.isEmpty, !fileExistsAtScriptPath {
                        Label(L10n.tr("editor.script.file_missing"),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if !scriptFilePath.isEmpty, let content = scriptPreview {
                        ScrollView {
                            let visible = String(content.prefix(2000))
                            Text(visible + (scriptPreviewTruncated || content.count > 2000 ? "\n..." : ""))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 200)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        validateScript()
                    } label: {
                        if isValidating {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(L10n.tr("editor.script.validate"))
                        }
                    }
                    .disabled(isValidating || !hasValidatableScript)
                    .pointerCursor()

                    if let result = validationResult {
                        ScriptValidationResultLabel(result: result)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Script Settings Tab

    private var scriptSettingsTab: some View {
        Form {
            Section(L10n.tr("editor.section.script")) {
                Picker(L10n.tr("editor.shell"), selection: shellSelection) {
                    ForEach(AvailableShells.load(including: shell), id: \.self) { s in
                        Text(s).tag(s)
                    }
                }

                WorkingDirectoryField(path: $workingDirectory)
            }

            if !isBackgroundService {
                Section {
                    LabeledContent(L10n.tr("editor.timeout")) {
                        HStack(spacing: 6) {
                            TextField("", value: $timeoutSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 80)
                                .multilineTextAlignment(.trailing)
                            if timeoutSeconds <= 0 {
                                Text(L10n.tr("editor.timeout.unlimited"))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(L10n.tr("editor.timeout.seconds"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text(L10n.tr("editor.timeout.hint"))
                }
            }

            if isBackgroundService {
                Section(L10n.tr("service.lifecycle")) {
                    Picker(L10n.tr("service.restart_policy"), selection: $serviceRestartPolicy) {
                        ForEach(ServiceRestartPolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    if serviceRestartPolicy != .never {
                        LabeledContent(L10n.tr("service.restart_delay")) {
                            HStack(spacing: 6) {
                                TextField("", value: $serviceRestartDelaySeconds, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 70)
                                    .multilineTextAlignment(.trailing)
                                Text(L10n.tr("editor.timeout.seconds"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    Toggle(L10n.tr("service.log.enabled"), isOn: $serviceLogEnabled)
                    if serviceLogEnabled {
                        TextField(L10n.tr("service.log.path"), text: $serviceLogPath)
                            .font(.system(.body, design: .monospaced))
                        LabeledContent(L10n.tr("service.log.max_size")) {
                            HStack(spacing: 6) {
                                TextField("", value: $serviceLogMaxSizeMB, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 70)
                                    .multilineTextAlignment(.trailing)
                                Text("MB").foregroundStyle(.secondary)
                            }
                        }
                        LabeledContent(L10n.tr("service.log.rotation_count")) {
                            TextField("", value: $serviceLogRotationCount, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 70)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                } header: {
                    Text(L10n.tr("service.log"))
                } footer: {
                    Text(L10n.tr("service.log.help"))
                }
            }

            Section {
                Toggle(L10n.tr("editor.ignore_exit_code"), isOn: $ignoreExitCode)
            } footer: {
                Text(L10n.tr("editor.ignore_exit_code.hint"))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Notification Tab

    private var notificationTab: some View {
        Form {
            // Content first, delivery channels below: the sections that follow
            // pick *how* a reminder shows up, this one picks *what* it says —
            // and it feeds all three of them (issue #48). Off by default, so
            // the notification wording only changes when the user asks for it.
            Section {
                Toggle(isOn: $notificationTemplateEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("editor.notify_template.enable"))
                        Text(L10n.tr("editor.notify_template.hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if notificationTemplateEnabled {
                    TextEditor(text: $notificationTemplate)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 60)
                        .scrollContentBackground(.hidden)
                }
            } header: {
                Text(L10n.tr("editor.notify_template"))
            } footer: {
                if notificationTemplateEnabled {
                    Text(L10n.tr("editor.notify_template.placeholders"))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                Toggle(L10n.tr("editor.notify_success"), isOn: $notifyOnSuccess)
                Toggle(L10n.tr("editor.notify_failure"), isOn: $notifyOnFailure)
                // Inline hint (issue #39): the label alone doesn't tell users
                // what "Action Feedback" actually does.
                Toggle(isOn: $notifyOnAction) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("editor.notify_action"))
                        Text(L10n.tr("editor.notify_action.hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                // Inline label so the helper text sits right under its toggle row
                // (Section footer would push it to the bottom of the whole section card,
                // visually divorcing it from the toggle that controls it).
                Toggle(isOn: $notifyOnlyWhenOutput) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("editor.notify_only_when_output"))
                        if notifyOnSuccess && notifyOnlyWhenOutput {
                            Text(L10n.tr("editor.notify_only_when_output.hint"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .disabled(!notifyOnSuccess)
            } header: {
                Text(L10n.tr("editor.section.notification"))
            } footer: {
                Text(L10n.tr("editor.notify_hint"))
            }

            Section {
                Toggle(L10n.tr("editor.strong_reminder"), isOn: $strongReminder)
            } footer: {
                Text(L10n.tr("editor.strong_reminder_hint"))
            }
        }
        .formStyle(.grouped)
    }

    private var shellSelection: Binding<String> {
        Binding(get: { shell }, set: { newShell in
            let previous = "#!\(shell)"
            shell = newShell
            guard scriptSource == .inline else { return }
            // Only update the generated line, preserving user-supplied interpreters.
            if scriptBody == previous || scriptBody.hasPrefix(previous + "\n") {
                scriptBody = "#!\(newShell)" + scriptBody.dropFirst(previous.count)
            } else if scriptBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scriptBody = "#!\(newShell)\n"
            }
        })
    }

    // MARK: - Script Validation

    private var scriptPreviewIdentity: String {
        scriptSource == .file ? Self.normalizePath(scriptFilePath) : ""
    }

    /// Cheap redraw-time check. Reading a file's contents belongs to the explicit
    /// validation action, never SwiftUI body evaluation.
    private var hasValidatableScript: Bool {
        let hasPreRun = !preRunCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch scriptSource {
        case .inline:
            return hasPreRun || Self.hasCommand(scriptBody)
        case .file:
            return hasPreRun || fileExistsAtScriptPath
        }
    }

    private func resetValidation() {
        validationTask?.cancel()
        validationTask = nil
        validationResult = nil
        isValidating = false
    }

    /// Validation lives entirely in `ScriptValidator` — this screen used to carry its
    /// own near-duplicate copy, which is how the shebang fix landed in one of the two
    /// and not the other.
    private func validateScript() {
        guard hasValidatableScript else { return }

        isValidating = true
        validationResult = nil
        let source = scriptSource
        let inlineBody = scriptBody
        let filePath = Self.normalizePath(scriptFilePath)
        let pre = preRunCommand
        let selectedShell = shell

        validationTask = Task {
            let body: String
            if source == .file {
                body = await Task.detached(priority: .userInitiated) {
                    (try? String(contentsOfFile: filePath, encoding: .utf8)) ?? ""
                }.value
            } else {
                body = inlineBody
            }
            let result = await ScriptValidator.validate(
                scriptBody: body, preRun: pre, uiShell: selectedShell
            )
            guard !Task.isCancelled else { return }
            validationResult = result
            validationTask = nil
            isValidating = false
        }
    }

    // MARK: - Helpers

    /// Time zone the schedule pickers interpret their wall-clock values in.
    private var editorTimeZone: TimeZone {
        timeZoneID.flatMap(TimeZone.init(identifier:)) ?? .current
    }

    private var editorCalendar: Calendar {
        var cal = Calendar.current
        cal.timeZone = editorTimeZone
        return cal
    }

    /// Re-anchor an instant so its wall-clock reading in `new` matches what it
    /// read in `old` — switching the zone keeps "09:00" meaning 09:00.
    private func rebase(_ date: Date, from old: TimeZone, to new: TimeZone) -> Date {
        var fromCal = Calendar.current
        fromCal.timeZone = old
        var toCal = Calendar.current
        toCal.timeZone = new
        let comps = fromCal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return toCal.date(from: comps) ?? date
    }

    /// User picked a different zone in the popover: keep every displayed
    /// wall-clock time put instead of letting the instants shift.
    private func timeZoneChanged(from oldID: String?, to newID: String?) {
        let old = oldID.flatMap(TimeZone.init(identifier:)) ?? .current
        let new = newID.flatMap(TimeZone.init(identifier:)) ?? .current
        guard old != new else { return }
        scheduledDate = rebase(scheduledDate, from: old, to: new)
        additionalTimes = additionalTimes.map { rebase($0, from: old, to: new) }
        endRepeatDate = rebase(endRepeatDate, from: old, to: new)
    }

    private func closeWindow() {
        editorState.close()
        // Close the editor window by finding it
        for window in NSApp.windows where window.identifier?.rawValue == "editor" || window.title == L10n.tr("editor.title.edit") || window.title == L10n.tr("editor.title.new") {
            window.close()
            return
        }
        NSApp.keyWindow?.close()
    }

    private var scheduleConfiguration: TaskScheduleConfiguration {
        TaskScheduleConfiguration(
            isManualOnly: isManualOnly,
            hasDate: hasDate,
            hasTime: hasTime,
            scheduledDate: scheduledDate,
            repeatType: repeatType,
            customIntervalValue: customIntervalValue,
            customIntervalUnit: customIntervalUnit,
            useCron: useCron,
            cronExpression: cronExpression,
            additionalTimes: additionalTimes.map { editorCalendar.dateComponents([.hour, .minute], from: $0) },
            endRepeatType: endRepeatType,
            endRepeatDate: endRepeatDate,
            endRepeatCount: endRepeatCount,
            jitterSeconds: jitterSeconds,
            timeZoneID: timeZoneID,
            runMissedExecution: runMissedExecution,
            runOnLaunch: runOnLaunch
        )
    }

    private func previewNextRun() -> Date? {
        scheduleConfiguration.nextRun(taskID: task?.id ?? newTaskID, executionCount: task?.executionCount ?? 0)
    }

    /// Cleans up a hand-entered path so the common paste shapes just work:
    /// `~` expansion, surrounding whitespace, the quotes a shell adds when you
    /// copy a path containing spaces, and the backslash escapes Finder's
    /// "Copy as Pathname" leaves behind.
    static func normalizePath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip one matched pair of surrounding quotes.
        for quote in ["\"", "'"] where path.count >= 2
            && path.hasPrefix(quote) && path.hasSuffix(quote) {
            path = String(path.dropFirst().dropLast())
            break
        }
        path = path.replacingOccurrences(of: "\\ ", with: " ")
        path = path.trimmingCharacters(in: .whitespaces)
        return (path as NSString).expandingTildeInPath
    }

    /// Whether the entered path resolves to a readable regular file.
    /// Drives the inline warning; `canSave` enforces the same rule.
    private var fileExistsAtScriptPath: Bool {
        let path = Self.normalizePath(scriptFilePath)
        guard !path.isEmpty else { return false }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return exists && !isDir.boolValue
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [
            .shellScript, .pythonScript,
            .plainText, .sourceCode,
            .unixExecutable,
            UTType(filenameExtension: "sh") ?? .plainText,
            UTType(filenameExtension: "zsh") ?? .plainText,
            UTType(filenameExtension: "rb") ?? .plainText,
            UTType(filenameExtension: "js") ?? .plainText,
        ]
        panel.message = L10n.tr("editor.script.choose_file")

        if panel.runModal() == .OK, let url = panel.url {
            scriptFilePath = url.path(percentEncoded: false)
        }
    }

    nonisolated static func defaultTimeout(in defaults: UserDefaults) -> Int {
        // Settings writes an integer, while launch arguments provide strings.
        defaults.string(forKey: "defaultTimeout").flatMap(Int.init) ?? 300
    }

    private func loadTask() {
        let trigger = editorState.openTrigger
        guard trigger != loadedTrigger else { return }
        loadedTrigger = trigger
        newTaskID = UUID()
        resetValidation()
        defer {
            initialDraft = draft
            editorState.hasUnsavedChanges = false
        }

        // Reset to defaults for new task
        name = ""
        isEnabled = true
        isBackgroundService = editorState.creationKind == .background
        isManualOnly = isBackgroundService || editorState.creationKind == .manual
        serviceAutoStart = true
        serviceRestartPolicy = .onFailure
        serviceRestartDelaySeconds = 3
        serviceLogEnabled = true
        serviceLogPath = ""
        serviceLogMaxSizeMB = 10
        serviceLogRotationCount = 5
        scheduledDate = Date()
        additionalTimes = []
        hasDate = true
        hasTime = true
        repeatType = .daily
        endRepeatType = .never
        endRepeatDate = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
        endRepeatCount = 10
        customIntervalValue = 1
        customIntervalUnit = .day
        useCron = false
        cronExpression = "*/5 * * * *"
        jitterSeconds = 0
        timeZoneID = nil
        let defaults = UserDefaults.standard
        shell = defaults.string(forKey: "defaultShell") ?? "/bin/zsh"
        scriptBody = "#!\(shell)\n"
        scriptSource = .inline
        scriptFilePath = ""
        preRunCommand = ""
        preRunEnabled = false
        workingDirectory = ""
        timeoutSeconds = isBackgroundService ? -1 : Self.defaultTimeout(in: defaults)
        runMissedExecution = false
        runOnLaunch = false
        notifyOnSuccess = true
        notifyOnFailure = true
        notifyOnAction = false
        notifyOnlyWhenOutput = false
        notificationTemplateEnabled = false
        notificationTemplate = ""
        strongReminder = false
        ignoreExitCode = false
        selectedTab = 0

        guard let task else { return }
        name = task.name
        isEnabled = task.isEnabled
        shell = task.shell
        scriptBody = task.scriptBody
        preRunCommand = task.preRunCommand
        preRunEnabled = !task.preRunCommand.isEmpty
        workingDirectory = task.workingDirectory ?? ""
        timeoutSeconds = task.timeoutSeconds
        notifyOnSuccess = task.notifyOnSuccess
        notifyOnFailure = task.notifyOnFailure
        notifyOnAction = task.notifyOnAction
        notifyOnlyWhenOutput = task.notifyOnlyWhenOutput
        notificationTemplateEnabled = task.notificationTemplateEnabled
        notificationTemplate = task.notificationTemplate
        strongReminder = task.strongReminder
        ignoreExitCode = task.ignoreExitCode
        repeatType = task.repeatType
        endRepeatType = task.endRepeatType
        endRepeatDate = task.endRepeatDate ?? Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
        endRepeatCount = task.endRepeatCount ?? 10
        customIntervalValue = task.customIntervalValue
        customIntervalUnit = task.customIntervalUnit
        runMissedExecution = task.runMissedExecution
        runOnLaunch = task.runOnLaunch
        isManualOnly = task.isManualOnly
        isBackgroundService = task.isBackgroundService
        LaunchAtLogin.shared.refresh()
        serviceAutoStart = task.isEnabled && task.serviceAutoStart && LaunchAtLogin.shared.isEnabled
        serviceRestartPolicy = task.serviceRestartPolicy
        serviceRestartDelaySeconds = task.serviceRestartDelaySeconds
        serviceLogEnabled = task.serviceLogEnabled
        serviceLogPath = task.serviceLogPath ?? ""
        serviceLogMaxSizeMB = task.serviceLogMaxSizeMB
        serviceLogRotationCount = task.serviceLogRotationCount
        hasDate = task.hasDate
        hasTime = task.hasTime
        jitterSeconds = task.jitterSeconds
        timeZoneID = task.timeZoneIdentifier
        // Cron tasks (editor-created or crontab-imported) load back into cron
        // mode instead of the approximated repeatType.
        if task.schedule == .cron, let expr = task.cronExpression, !expr.isEmpty {
            useCron = true
            cronExpression = expr
        }

        if let date = task.scheduledDate {
            scheduledDate = date
        }

        // Project stored HH:mm components onto today so SwiftUI's DatePicker has
        // a real Date to bind to. Day part is discarded again at save time.
        // Uses the task-zone calendar: the pickers render in that zone, so the
        // projected instants must carry the same wall-clock reading there.
        let cal = editorCalendar
        let today = cal.startOfDay(for: Date())
        additionalTimes = task.additionalTimes.compactMap { tc in
            var c = cal.dateComponents([.year, .month, .day], from: today)
            c.hour = tc.hour
            c.minute = tc.minute
            return cal.date(from: c)
        }

        if let filePath = task.scriptFilePath, !filePath.isEmpty {
            scriptSource = .file
            scriptFilePath = filePath
        } else {
            scriptSource = .inline
        }
    }

    private func save() {
        if isBackgroundService && serviceAutoStart && !LaunchAtLogin.shared.setEnabled(true) {
            return
        }
        let target = task ?? ScheduledTask()
        if task == nil { target.id = newTaskID }
        let wasBackgroundService = target.isBackgroundService
        let wasManualOnly = target.isManualOnly
        let oldName = target.name

        target.name = name.trimmingCharacters(in: .whitespaces)
        target.shell = shell
        target.preRunCommand = preRunCommand
        target.workingDirectory = workingDirectory.isEmpty ? nil : workingDirectory
        target.timeoutSeconds = timeoutSeconds
        target.notifyOnSuccess = notifyOnSuccess
        target.notifyOnFailure = notifyOnFailure
        target.notifyOnAction = notifyOnAction
        target.notifyOnlyWhenOutput = notifyOnlyWhenOutput
        target.notificationTemplateEnabled = notificationTemplateEnabled
        target.notificationTemplate = notificationTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        target.strongReminder = strongReminder
        target.ignoreExitCode = ignoreExitCode
        target.isEnabled = isBackgroundService || isEnabled
        target.updatedAt = Date()

        target.isBackgroundService = isBackgroundService
        target.serviceAutoStart = serviceAutoStart
        target.serviceRestartPolicy = serviceRestartPolicy
        target.serviceRestartDelaySeconds = max(1, serviceRestartDelaySeconds)
        target.serviceLogEnabled = serviceLogEnabled
        let normalizedServiceLogPath = Self.normalizePath(serviceLogPath)
        target.serviceLogPath = normalizedServiceLogPath.isEmpty ? nil : normalizedServiceLogPath
        target.serviceLogMaxSizeMB = max(1, serviceLogMaxSizeMB)
        target.serviceLogRotationCount = max(0, serviceLogRotationCount)
        if isBackgroundService { target.timeoutSeconds = -1 }
        scheduleConfiguration.apply(to: target)

        switch scriptSource {
        case .file:
            // Persist the resolved path — a stored `~/…` would fail to run.
            target.scriptFilePath = Self.normalizePath(scriptFilePath)
            target.scriptBody = ""
        case .inline:
            target.scriptFilePath = nil
            target.scriptBody = scriptBody
        }

        if target.isEnabled {
            target.nextRunAt = TaskScheduler.shared.computeNextRunDate(for: target)
        } else {
            target.nextRunAt = nil
        }

        if task == nil {
            modelContext.insert(target)
        }

        if task != nil, !target.isBackgroundService, !target.isManualOnly,
           oldName != target.name || wasBackgroundService || wasManualOnly {
            for log in target.executionLogs {
                do {
                    try TaskLogFiles.materializeHistoryFile(for: log)
                } catch {
                    NSLog("⚠️ History log file update failed: \(error)")
                }
            }
        }

        do {
            try modelContext.save()
        } catch {
            // Keep window open so the user can retry or copy out their edits.
            if task == nil {
                modelContext.delete(target)
            }
            presentErrorAlert(titleKey: "error.save_failed.title",
                              messageKey: "error.save_failed.message",
                              error: error)
            return
        }
        TaskScheduler.shared.rebuildSchedule()
        let isRunning = TaskScheduler.shared.runningTaskIDs.contains(target.id)
        let isWaitingForRestart = ScriptExecutor.shared.serviceRestartDates[target.id] != nil
        if ((isRunning || isWaitingForRestart)
            && (!target.isEnabled || (wasBackgroundService && !target.isBackgroundService)))
            || (isWaitingForRestart && target.serviceRestartPolicy == .never) {
            ScriptExecutor.shared.cancel(taskId: target.id)
        }
        EditorState.shared.lastSavedTask = target
        closeWindow()
    }
}
