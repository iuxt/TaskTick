import SwiftUI
import SwiftData
import TaskTickCore

struct MainWindowView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @StateObject private var editorState = EditorState.shared
    @StateObject private var taskSelection = TaskSelectionState.shared
    @State private var searchText = ""
    @State private var taskKindFilter: TaskKindFilter = .all
    @AppStorage("taskSortOption") private var sortOptionRaw = TaskSortOption.lastRunDesc.rawValue
    @Binding var showingCrontabImport: Bool

    var body: some View {
        NavigationSplitView {
            TaskListView(
                selectedTask: $taskSelection.selectedTask,
                sortOptionRaw: $sortOptionRaw,
                kindFilter: $taskKindFilter,
                searchText: $searchText
            )
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 350)
                // Keep the sidebar toolbar down to a single item. macOS 26 sizes
                // toolbar overflow against the *column* width, so a second item
                // pushed "+" into the "»" overflow menu at narrow sidebar widths
                // (issue #46). Sorting now lives in the filter bar instead.
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            ForEach(TaskCreationKind.allCases, id: \.self) { kind in
                                Button {
                                    if editorState.openNew(kind: kind) {
                                        openWindow(id: "editor")
                                    }
                                } label: {
                                    Label(kind.filter.label, systemImage: kind.filter.systemImage)
                                }
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .help(L10n.tr("command.new_task"))
                    }
                }
        } detail: {
            if let task = taskSelection.selectedTask {
                TaskDetailView(task: task)
                    .id(task.id)
            } else {
                ContentUnavailableView {
                    Label(L10n.tr("task.select.title"), systemImage: "checklist")
                } description: {
                    Text(L10n.tr("task.select.description"))
                }
            }
        }
        .sheet(isPresented: $showingCrontabImport) {
            CrontabImportView()
        }
        .onChange(of: editorState.lastSavedTask) { _, newTask in
            if let task = newTask {
                if !taskKindFilter.includes(task) { taskKindFilter = .all }
                if !taskKindFilter.includes(task, search: searchText) { searchText = "" }
                taskSelection.selectedTask = task
                editorState.lastSavedTask = nil
            }
        }
        .onAppear {
            // Capture `openWindow` so AppDelegate / other non-View contexts
            // can reopen the main window after it's been closed (Window(id:)
            // destroys the NSWindow on close — only SwiftUI's openWindow
            // can resurrect it).
            WindowOpener.shared.openMain = { openWindow(id: "main") }
        }
    }
}
