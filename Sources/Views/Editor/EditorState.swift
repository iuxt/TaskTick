import AppKit
import Combine
import TaskTickCore

enum TaskCreationKind: CaseIterable {
    case scheduled, manual, background

    var filter: TaskKindFilter {
        switch self {
        case .scheduled: .scheduled
        case .manual: .manual
        case .background: .background
        }
    }
}

/// Shared state for the task editor window.
@MainActor
final class EditorState: ObservableObject {
    static let shared = EditorState()

    @Published var taskToEdit: ScheduledTask?
    @Published var isPresented = false
    @Published var lastSavedTask: ScheduledTask?
    /// Determines the tailored defaults and tabs used when creating a task.
    @Published var creationKind: TaskCreationKind = .scheduled
    /// Incremented on every open call to force TaskEditorView to reload.
    @Published var openTrigger = 0

    var hasUnsavedChanges = false

    private init() {}

    func confirmDiscard() -> Bool {
        guard hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = L10n.tr("editor.discard.title")
        alert.addButton(withTitle: L10n.tr("editor.cancel"))
        alert.addButton(withTitle: L10n.tr("editor.discard")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func openNew(kind: TaskCreationKind = .scheduled) -> Bool {
        guard confirmDiscard() else { return false }
        hasUnsavedChanges = false
        taskToEdit = nil
        creationKind = kind
        openTrigger += 1
        isPresented = true
        return true
    }

    func openEdit(_ task: ScheduledTask) -> Bool {
        if isPresented, taskToEdit == task { return true }
        guard confirmDiscard() else { return false }
        hasUnsavedChanges = false
        taskToEdit = task
        creationKind = task.isBackgroundService ? .background : (task.isManualOnly ? .manual : .scheduled)
        openTrigger += 1
        isPresented = true
        return true
    }

    func close() {
        hasUnsavedChanges = false
        isPresented = false
        taskToEdit = nil
    }
}
