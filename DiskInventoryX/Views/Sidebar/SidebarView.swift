//
//  SidebarView.swift
//  DiskInventoryX
//
//  Sidebar showing file kind statistics
//

import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var fileTypesExpanded = false
    @State private var confirmsEmptyTrash = false

    var body: some View {
        List(selection: $appState.selectedKind) {
            Section(isExpanded: $fileTypesExpanded) {
                if appState.kindStatistics.isEmpty {
                    Text("No data")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.kindStatistics) { stat in
                        FileKindRow(statistic: stat)
                            .tag(stat.kindName)
                    }
                }
            } header: {
                Text("File Types in Results")
            }

            if let root = appState.rootNode {
                Section("Summary") {
                    LabeledContent(root.isSizePending || root.isSizeIncomplete ? "Measured Size" : "Total Size") {
                        summaryValue(FileSizeFormatter.summaryString(from: root.size))
                    }

                    trashRow

                    LabeledContent("File Types") {
                        summaryValue("\(appState.kindStatistics.count)")
                    }

                    let totalFiles = appState.kindStatistics.reduce(0) { $0 + $1.count }
                    LabeledContent("Files in Results") {
                        summaryValue("\(totalFiles)")
                    }
                }
                .lineLimit(1)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("File Types")
        .task(id: TrashMeasurement(generation: appState.trashGeneration, isScanning: appState.isScanning)) {
            // Wait for the scan so the two walks do not compete for the same disk.
            if !appState.isScanning { await appState.refreshTrashUsage() }
        }
        .confirmationDialog("Empty the Trash?", isPresented: $confirmsEmptyTrash) {
            Button("Empty Trash", role: .destructive, action: appState.emptyTrash)
        } message: {
            if case .measured(let bytes) = appState.trashUsage {
                Text("Finder will permanently erase the \(FileSizeFormatter.summaryString(from: bytes)) in the Trash. You can't undo this.")
            } else {
                Text("Finder will permanently erase the items in the Trash. You can't undo this.")
            }
        }
    }

    /// Values keep their full width. A narrow sidebar shortens the label instead.
    private func summaryValue(_ text: String) -> some View {
        Text(text)
            .monospacedDigit()
            .fixedSize()
    }

    private var trashRow: some View {
        LabeledContent("Trash") {
            Menu {
                trashActions
            } label: {
                switch appState.trashUsage {
                case .measuring: summaryValue("Measuring…")
                case .measured(let bytes): summaryValue(FileSizeFormatter.summaryString(from: bytes))
                case .unavailable: summaryValue("No access")
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(appState.isEmptyingTrash)
            .help(appState.trashUsage == .unavailable
                ? "macOS did not allow reading the Trash. Allow Full Disk Access to measure it."
                : "Space used by the Trash on this Mac's main disk")
        }
        .contextMenu { trashActions }
    }

    @ViewBuilder
    private var trashActions: some View {
        Button("Open Trash in Finder", action: appState.openTrashInFinder)
        if appState.trashUsage == .unavailable {
            Button("Allow Full Disk Access…", action: appState.openFullDiskAccessSettings)
        }
        Divider()
        Button("Empty Trash…", role: .destructive) { confirmsEmptyTrash = true }
            .disabled(appState.trashUsage == .measured(0))
    }
}

private struct TrashMeasurement: Equatable {
    let generation: Int
    let isScanning: Bool
}

struct FileKindRow: View {
    let statistic: FileKindStatistic

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statistic.color)
                .frame(width: 12, height: 12)

            VStack(alignment: .leading, spacing: 2) {
                Text(statistic.kindName)
                    .lineLimit(1)

                Text("\(statistic.formattedCount) files")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(statistic.formattedSize)
                .font(.body)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

#Preview {
    SidebarView()
        .environmentObject(AppState())
        .frame(width: 250, height: 400)
}
