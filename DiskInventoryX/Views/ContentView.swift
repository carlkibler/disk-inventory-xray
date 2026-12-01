//
//  ContentView.swift
//  DiskInventoryX
//
//  Main application view with NavigationSplitView
//

import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appState: AppState
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        Group {
            if appState.rootNode == nil && !appState.isScanning {
                WelcomeView()
            } else {
                browserView
            }
        }
        .background {
            WindowSizer()
                .frame(width: 0, height: 0)
        }
        .alert("Error", isPresented: .constant(appState.errorMessage != nil)) {
            Button("OK") {
                appState.errorMessage = nil
            }
        } message: {
            Text(appState.errorMessage ?? "")
        }
        .alert("Can't Move to Trash", isPresented: .constant(appState.trashProtectionMessage != nil)) {
            Button("OK") {
                appState.trashProtectionMessage = nil
            }
        } message: {
            Text(appState.trashProtectionMessage ?? "")
        }
        .sheet(isPresented: .constant(!appState.pendingTrashNodes.isEmpty)) {
            TrashConfirmationView(nodes: appState.pendingTrashNodes, usesAllocatedSize: appState.scanUsesAllocatedSize) {
                appState.cancelMoveToTrash()
            } confirm: {
                appState.confirmMoveToTrash()
            }
        }
    }

    private var browserView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 340)
        } detail: {
            HSplitView {
                FileListView()
                    .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                if appState.showTreeMap {
                    TreeMapContainerView()
                        .frame(minWidth: 180, idealWidth: 240, maxWidth: 320, maxHeight: .infinity)
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: { appState.showOpenPanel() }) {
                    Label("Open Folder", systemImage: "folder")
                }
                .help("Open a folder to analyze")

                Divider()

                Button(action: { appState.zoomIn() }) {
                    Label("Zoom In", systemImage: "plus.magnifyingglass")
                }
                .help("Zoom into selected folder")
                .disabled(!(appState.selectedNode?.canInspectContents ?? false))

                Button(action: { appState.zoomOut() }) {
                    Label("Zoom Out", systemImage: "minus.magnifyingglass")
                }
                .help("Zoom out to parent folder")
                .disabled(appState.zoomStack.isEmpty)

                Button(action: { appState.zoomToRoot() }) {
                    Label("Zoom to Root", systemImage: "arrow.up.to.line")
                }
                .help("Zoom to root folder")
                .disabled(appState.zoomedNode == nil)

                Divider()

                Button(action: {
                    Task { await appState.refresh() }
                }) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Rescan current folder")
                .disabled(appState.rootNode == nil)

                Divider()

                Button(action: { appState.showTreeMap.toggle() }) {
                    Label(appState.showTreeMap ? "Hide Treemap" : "Show Treemap", systemImage: "sidebar.right")
                }
                .help(appState.showTreeMap ? "Hide treemap" : "Show treemap")
            }
        }
        .navigationTitle(navigationTitle)
    }

    private var navigationTitle: String {
        if let zoomed = appState.zoomedNode {
            return zoomed.name
        } else if let root = appState.rootNode {
            return root.name
        } else {
            return "Disk Inventory X-Ray"
        }
    }
}

private struct TrashConfirmationView: View {
    let nodes: [FileNode]
    let usesAllocatedSize: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Move \(nodes.count == 1 ? "This Item" : "\(nodes.count) Items") to Trash?")
                .font(.title2.weight(.semibold))

            Text("Space can be reclaimed after the Trash is emptied. Shared data and snapshots can reduce the space recovered.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if nodes.contains(where: { $0.measuredEntry?.isDataless == true }) {
                Text("Moving an online-only item to the Trash may also remove it from cloud storage and synced devices.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Table(nodes) {
                TableColumn("Item") { node in
                    Text(node.displayPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                TableColumn(usesAllocatedSize ? "Allocated Size" : "Logical Size") { node in
                    Text(FileSizeFormatter.string(from: node.size))
                        .monospacedDigit()
                }
                .width(108)
            }
            .frame(minHeight: 220)

            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Move to Trash", role: .destructive, action: confirm)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 600)
        .interactiveDismissDisabled()
    }
}

private struct WindowSizer: NSViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            resize(view.window, context: context)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            resize(view.window, context: context)
        }
    }

    private func resize(_ window: NSWindow?, context: Context) {
        guard let window, !context.coordinator.hasSizedWindow else { return }
        context.coordinator.hasSizedWindow = true
        window.setContentSize(NSSize(width: 1000, height: 650))
        window.center()
    }

    final class Coordinator {
        var hasSizedWindow = false
    }
}

// MARK: - Welcome View

struct WelcomeView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        ContentUnavailableView {
            Text("Choose What to Scan")
                .font(.title.weight(.semibold))
        } description: {
            Text("Scan your user folder, your main disk, or another directory.")
                .frame(width: 380)
        } actions: {
            VStack(spacing: 10) {
                Button {
                    Task {
                        await appState.scanPreset(url: FileManager.default.homeDirectoryForCurrentUser)
                    }
                } label: {
                    Text("User Folder (\(FileManager.default.homeDirectoryForCurrentUser.path))")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    Task {
                        await appState.scanPreset(url: URL(fileURLWithPath: "/", isDirectory: true))
                    }
                } label: {
                    Text("Entire Main Disk")
                        .frame(maxWidth: .infinity)
                }

                Button {
                    appState.showOpenPanel()
                } label: {
                    Text("Choose Directory…")
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(width: 280)
        }
    }
}

// MARK: - TreeMap Container

struct TreeMapContainerView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Group {
            if let root = appState.displayRoot {
                TreeMapView(
                    root: root,
                    selectedNode: $appState.selectedNode,
                    colorProvider: { appState.color(for: $0) }
                )
            } else {
                Color.clear
            }
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
        .frame(width: 1000, height: 700)
}
