//
//  FileListView.swift
//  DiskInventoryX
//
//  Outline view showing file hierarchy
//

import SwiftUI
import AppKit

struct FileListView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Group {
            if let root = appState.displayRoot {
                VStack(spacing: 0) {
                    FileOutlineView(root: root, generation: appState.treeGeneration)
                        .overlay {
                            if root.children.isEmpty {
                                emptyState(for: root)
                            }
                        }
                    scanStatus
                }
            } else if appState.isScanning {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Finding the largest folders…")
                        .font(.headline)
                    if let progress = appState.scanProgress {
                        Text("\(progress.filesScanned.formatted()) files and \(progress.foldersScanned.formatted()) folders measured")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Button("Stop scanning", action: appState.stopScan)
                        .buttonStyle(.borderless)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
            }
        }
        .navigationTitle("Files")
    }

    @ViewBuilder
    private func emptyState(for root: FileNode) -> some View {
        if root.isScanExcluded {
            ContentUnavailableView("Some Locations Were Skipped", systemImage: "externaldrive.badge.exclamationmark")
        } else if !root.hasLoadedContents && (appState.isScanning || appState.isInspecting) {
            ContentUnavailableView("Reading Folder…", systemImage: "folder")
        } else if root.isSizeIncomplete {
            ContentUnavailableView("Folder Was Partially Scanned", systemImage: "exclamationmark.triangle")
        } else {
            ContentUnavailableView("Folder Is Empty", systemImage: "folder")
        }
    }

    @ViewBuilder
    private var scanStatus: some View {
        if appState.isScanning || appState.isInspecting {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if appState.isInspecting {
                    Text("Reading folder contents…")
                } else {
                    Text("Measured so far · \((appState.scanProgress?.filesScanned ?? 0).formatted()) files · \((appState.scanProgress?.foldersScanned ?? 0).formatted()) folders")
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("Stop", action: appState.stopScan).buttonStyle(.borderless)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        } else if let root = appState.rootNode, root.isSizeIncomplete || root.isScanExcluded {
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                Text(root.isSizeIncomplete ? "Some sizes are partial." : "Locations outside the scan scope were skipped.")
                Spacer()
                diagnosticsButton
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        } else if appState.scanDiagnosticReport != nil {
            HStack { Spacer(); diagnosticsButton }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
        }
    }

    @ViewBuilder
    private var diagnosticsButton: some View {
        if appState.scanDiagnosticReport != nil {
            Button("Copy scan diagnostics", action: appState.copyScanDiagnostics)
                .buttonStyle(.borderless)
                .help("Copy local scan timings and counts")
        }
    }
}

// MARK: - Outline

/// AppKit outline so the tree gets native keyboard handling: arrows move, left and right
/// collapse and expand, Option-Right expands a whole subtree, typing jumps to a name.
struct FileOutlineView: NSViewRepresentable {
    let root: FileNode
    let generation: Int
    @EnvironmentObject private var appState: AppState

    func makeCoordinator() -> Coordinator {
        Coordinator(appState: appState)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = NSOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .inset
        outline.usesAlternatingRowBackgroundColors = true
        outline.rowHeight = 24
        outline.indentationPerLevel = 14
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.doubleAction = #selector(Coordinator.zoomIntoClickedRow(_:))

        let scrollView = NSScrollView()
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        context.coordinator.outlineView = outline
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.appState = appState
        if coordinator.root !== root || coordinator.generation != generation {
            let rootChanged = coordinator.root !== root
            coordinator.reload(root: root, generation: generation, rootChanged: rootChanged)
            if rootChanged, let outline = coordinator.outlineView {
                DispatchQueue.main.async {
                    outline.window?.makeFirstResponder(outline)
                }
            }
        }
        coordinator.syncSelection(to: appState.selectedNode)
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var appState: AppState
        var root: FileNode?
        var generation = 0
        weak var outlineView: NSOutlineView?
        private var isSyncingSelection = false
        private var expandedNodes: Set<ObjectIdentifier> = []
        private let cellIdentifier = NSUserInterfaceItemIdentifier("FileRowCell")

        init(appState: AppState) {
            self.appState = appState
        }

        private func node(for item: Any?) -> FileNode? {
            item == nil ? root : item as? FileNode
        }

        @MainActor
        func reload(root: FileNode, generation: Int, rootChanged: Bool) {
            self.root = root
            self.generation = generation
            guard let outlineView else { return }
            let previousExpanded = rootChanged ? [] : expandedNodes
            expandedNodes.removeAll()
            isSyncingSelection = true
            defer { isSyncingSelection = false }
            outlineView.reloadData()
            var queue = root.children
            while let node = queue.popLast() {
                guard previousExpanded.contains(node.id) else { continue }
                outlineView.expandItem(node)
                if outlineView.isItemExpanded(node) {
                    expandedNodes.insert(node.id)
                    queue.append(contentsOf: node.children)
                }
            }
            let selectedRows = appState.selectedNodes.map { outlineView.row(forItem: $0) }
            if !selectedRows.isEmpty {
                outlineView.selectRowIndexes(IndexSet(selectedRows.filter { $0 >= 0 }), byExtendingSelection: false)
            }
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            node(for: item)?.children.count ?? 0
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            node(for: item)!.children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? FileNode else { return false }
            return !node.children.isEmpty || (node.canInspectContents && !node.hasLoadedContents)
        }

        func outlineViewItemWillExpand(_ notification: Notification) {
            guard !isSyncingSelection, let node = notification.userInfo?["NSObject"] as? FileNode,
                  node.canInspectContents, !node.hasLoadedContents else { return }
            appState.inspect(node)
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
            expandedNodes.insert(ObjectIdentifier(node))
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
            expandedNodes.remove(ObjectIdentifier(node))
        }

        // MARK: Delegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? FileNode else { return nil }
            let cell = outlineView.makeView(withIdentifier: cellIdentifier, owner: nil) as? FileRowCellView
                ?? FileRowCellView(identifier: cellIdentifier)
            cell.configure(node: node, appState: appState)
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
            (item as? FileNode)?.name
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outlineView else { return }
            let nodes = outlineView.selectedRowIndexes.compactMap { outlineView.item(atRow: $0) as? FileNode }
            MainActor.assumeIsolated {
                appState.selectedNodes = Set(nodes)
                appState.selectedNode = nodes.first
            }
        }

        @objc func zoomIntoClickedRow(_ sender: Any?) {
            guard let outlineView, outlineView.clickedRow >= 0,
                  let node = outlineView.item(atRow: outlineView.clickedRow) as? FileNode,
                  node.isDirectory else { return }
            MainActor.assumeIsolated {
                appState.selectedNode = node
                appState.zoomIn()
            }
        }

        // MARK: Selection sync

        /// Mirrors a selection made elsewhere (the treemap, a deletion) into the outline,
        /// expanding ancestors so the row is visible.
        @MainActor
        func syncSelection(to node: FileNode?) {
            guard let outlineView, !isSyncingSelection else { return }
            let selected = outlineView.selectedRowIndexes.compactMap { outlineView.item(atRow: $0) as? FileNode }

            guard let node else {
                if !selected.isEmpty {
                    isSyncingSelection = true
                    outlineView.deselectAll(nil)
                    isSyncingSelection = false
                }
                return
            }
            guard !selected.contains(where: { $0 === node }) else { return }

            var ancestors: [FileNode] = []
            var current = node.parent
            while let ancestor = current, ancestor !== root {
                ancestors.insert(ancestor, at: 0)
                current = ancestor.parent
            }
            guard current === root else { return }

            isSyncingSelection = true
            defer { isSyncingSelection = false }
            ancestors.forEach { ancestor in
                guard ancestor.hasLoadedContents else { return }
                outlineView.expandItem(ancestor)
            }
            let row = outlineView.row(forItem: node)
            guard row >= 0 else { return }
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            outlineView.scrollRowToVisible(row)
            if appState.selectedNodes != [node] {
                let appState = appState
                DispatchQueue.main.async { appState.selectedNodes = [node] }
            }
        }
    }
}

/// Hosts the SwiftUI row inside an AppKit cell so the row keeps its context menu and size bar.
private final class FileRowCellView: NSTableCellView {
    private let hostingView: NSHostingView<AnyView>
    private var node: FileNode?
    private weak var appState: AppState?

    init(identifier: NSUserInterfaceItemIdentifier) {
        hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: .zero)
        self.identifier = identifier
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(node: FileNode, appState: AppState) {
        self.node = node
        self.appState = appState
        render()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { render() }
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
    }

    private func render() {
        guard let node, let appState else { return }
        hostingView.rootView = AnyView(
            FileRow(node: node, emphasized: backgroundStyle == .emphasized)
                .environmentObject(appState)
        )
    }
}

// MARK: - Row

struct FileRow: View {
    let node: FileNode
    var emphasized = false
    @EnvironmentObject private var appState: AppState

    var body: some View {
        HStack(spacing: 8) {
            // Icon
            Image(nsImage: node.icon)
                .resizable()
                .frame(width: 16, height: 16)

            // Name
            Text(node.name)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if node.measuredEntry?.isDataless == true {
                Image(systemName: "icloud")
                    .foregroundStyle(.secondary)
                    .help(node.isDirectory ? "Online only. Contents were skipped." : "Online only. Size is based on available metadata.")
                    .accessibilityLabel("Online only")
            } else if node.isSizeIncomplete || node.isScanExcluded {
                Image(systemName: node.isScanExcluded ? "externaldrive.badge.exclamationmark" : "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help(node.isScanExcluded ? "Some locations were skipped" : "Some contents could not be measured")
            } else if node.isSizePending {
                Text("partial")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Measured so far. The folder total may increase as scanning continues.")
            }

            // Kind (for non-folders and folders shown as one block)
            if !node.isDirectory || node.isSummarized {
                Text(node.kindName)
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            if let date = node.measuredEntry?.modificationDate, !node.isSpecialItem {
                Text(date, format: .dateTime.year().month(.abbreviated).day())
                    .help("Last modified: \(date.formatted(date: .abbreviated, time: .shortened))")
                    .accessibilityLabel("Last modified \(date.formatted(date: .abbreviated, time: .shortened))")
                    .frame(width: 105, alignment: .trailing)
                    .foregroundStyle(.secondary)
            } else {
                Color.clear.frame(width: 105, height: 1)
            }

            // Size
            Text(FileSizeFormatter.string(from: node.size))
                .font(.body)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
                .help(sizeHelp)

            // Size bar
            SizeBar(
                size: node.size,
                maxSize: appState.displayRoot?.size ?? node.size,
                color: appState.color(for: node.kindName)
            )
            .frame(width: 60)
        }
        .foregroundStyle(emphasized ? Color.white : Color.primary)
        .padding(.trailing, 8)
        .contentShape(Rectangle())
        .contextMenu {
            FileNodeContextMenu(
                node: node,
                zoomAction: node.isDirectory && node.canInspectContents ? {
                    appState.selectedNode = node
                    appState.zoomIn()
                } : nil,
                trashAction: appState.canMoveItemsToTrash ? {
                    appState.moveToTrash(node)
                } : nil
            )
        }
    }

    private var sizeHelp: String {
        switch node.type {
        case .freeSpace:
            return "Available space reported by macOS."
        case .otherSpace, .unscannedSpace:
            return "Volume usage outside the measured results."
        default:
            return appState.scanUsesAllocatedSize
                ? "Allocated size attributed to this item. Shared data can reduce the space recovered from deletion."
                : "Logical size before filesystem allocation, compression, or sharing."
        }
    }
}

struct FileNodeContextMenu: View {
    let node: FileNode
    let zoomAction: (() -> Void)?
    let trashAction: (() -> Void)?

    var body: some View {
        Button("Show in Finder") {
            NSWorkspace.shared.selectFile(node.url.path, inFileViewerRootedAtPath: "")
        }
        .disabled(node.isSpecialItem)

        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.url.path, forType: .string)
        }
        .disabled(node.isSpecialItem)

        if node.isDirectory {
            Button("Open in Terminal") {
                openInTerminal(node.url)
            }
            .disabled(node.isSpecialItem)

            if let zoomAction {
                Button("Zoom Into", action: zoomAction)
            }
        }

        if let trashAction {
            Divider()

            Button("Move to Trash", role: .destructive, action: trashAction)
                .disabled(node.isSpecialItem)
        }
    }

    private func openInTerminal(_ directory: URL) {
        let workspace = NSWorkspace.shared

        if let ghostty = workspace.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty") {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.arguments = ["--working-directory=\(directory.path)"]
            configuration.createsNewApplicationInstance = true
            workspace.openApplication(at: ghostty, configuration: configuration) { _, error in
                if error != nil {
                    openInAppleTerminal(directory)
                }
            }
            return
        }

        openInAppleTerminal(directory)
    }

    private func openInAppleTerminal(_ directory: URL) {
        guard let terminal = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.apple.Terminal"
        ) else { return }

        NSWorkspace.shared.open(
            [directory],
            withApplicationAt: terminal,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }
}

struct SizeBar: View {
    let size: UInt64
    let maxSize: UInt64
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            let fraction = maxSize > 0 ? CGFloat(size) / CGFloat(maxSize) : 0

            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.gray.opacity(0.2))

                Rectangle()
                    .fill(color)
                    .frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: 8)
        .clipShape(RoundedRectangle(cornerRadius: 2))
    }
}

#Preview {
    let appState = AppState()

    let root = FileNode(url: URL(fileURLWithPath: "/"), name: "Root", isDirectory: true, size: 1000)
    let folder = FileNode(url: URL(fileURLWithPath: "/folder"), name: "Documents", isDirectory: true, size: 600)
    let file1 = FileNode(url: URL(fileURLWithPath: "/folder/a.txt"), name: "readme.txt", size: 100)
    let file2 = FileNode(url: URL(fileURLWithPath: "/folder/b.pdf"), name: "report.pdf", size: 500)
    folder.children = [file1, file2]
    let file3 = FileNode(url: URL(fileURLWithPath: "/c.app"), name: "App.app", isPackage: true, size: 400)
    root.children = [folder, file3]

    return FileListView()
        .environmentObject(appState)
        .frame(width: 400, height: 300)
        .onAppear {
            appState.rootNode = root
        }
}
