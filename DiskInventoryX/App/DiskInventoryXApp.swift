//
//  DiskInventoryXApp.swift
//  DiskInventoryX
//
//  Modern SwiftUI rewrite of Disk Inventory X
//  GPL v3 License
//

import SwiftUI

@main
struct DiskInventoryXApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Folder...") {
                    appState.showOpenPanel()
                }
                .keyboardShortcut("o")
            }

            CommandGroup(after: .toolbar) {
                Button(appState.showTreeMap ? "Hide Treemap" : "Show Treemap") {
                    appState.showTreeMap.toggle()
                }

                Divider()

                Button("Zoom In") {
                    appState.zoomIn()
                }
                .keyboardShortcut("+")
                .disabled(!(appState.selectedNode?.canInspectContents ?? false))

                Button("Zoom Out") {
                    appState.zoomOut()
                }
                .keyboardShortcut("-")
                .disabled(appState.zoomStack.isEmpty)

                Divider()

                Button("Refresh") {
                    Task {
                        await appState.refresh()
                    }
                }
                .keyboardShortcut("r")
                .disabled(appState.rootNode == nil)
            }

            CommandGroup(after: .pasteboard) {
                Divider()

                Button("Move to Trash") {
                    appState.requestMoveSelectedToTrash()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!appState.canMoveItemsToTrash
                    || (appState.selectedNodes.isEmpty && appState.selectedNode == nil))
            }
        }

        Settings {
            SettingsView()
        }
    }
}
