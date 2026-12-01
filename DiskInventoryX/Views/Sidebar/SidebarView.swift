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

                    if appState.showFreeSpace, let free = appState.volumeFreeSpace {
                        LabeledContent("Free Space") {
                            summaryValue(FileSizeFormatter.summaryString(from: free))
                        }
                    }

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
    }

    /// Values keep their full width. A narrow sidebar shortens the label instead.
    private func summaryValue(_ text: String) -> some View {
        Text(text)
            .monospacedDigit()
            .fixedSize()
    }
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
