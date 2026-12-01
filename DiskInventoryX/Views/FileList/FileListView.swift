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
        } else if root.isUnreadable {
            ContentUnavailableView(
                "macOS Did Not Allow Reading This Folder", systemImage: "lock",
                description: Text(appState.hasFullDiskAccess
                    ? "Its contents are not included in the sizes."
                    : "Allow Full Disk Access in System Settings > Privacy & Security to include its contents.")
            )
        } else if root.isSizeIncomplete {
            ContentUnavailableView("Folder Was Partially Scanned", systemImage: "folder.badge.questionmark")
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
        } else if appState.unreadableItemCount > 0 || appState.rootNode?.wasMeasurementStopped == true {
            HStack(spacing: 8) {
                if appState.unreadableItemCount > 0 {
                    let count = appState.unreadableItemCount
                    Image(systemName: "lock")
                    Text("macOS did not allow reading \(count.formatted()) \(count == 1 ? "item" : "items"). Their contents are not in these sizes.")
                        .lineLimit(1)
                    if !appState.hasFullDiskAccess {
                        Button("Allow Full Disk Access…", action: appState.openFullDiskAccessSettings)
                            .buttonStyle(.link)
                            .help("Opens System Settings. Turn on Disk Inventory X-Ray, reopen it, and scan again.")
                    }
                } else {
                    Image(systemName: "info.circle")
                    Text("Scanning was stopped. Sizes show what was measured.")
                }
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

enum FileColumn: String, CaseIterable {
    case name, kind, modified, size

    var title: String {
        switch self {
        case .name: return "Name"
        case .kind: return "Kind"
        case .modified: return "Modified"
        case .size: return "Size"
        }
    }

    var toolTip: String {
        switch self {
        case .name: return "Click to sort by name"
        case .kind: return "The type of file. Document means macOS does not recognize the type."
        case .modified: return "When the item itself was last changed"
        case .size: return "Space used on disk, with a bar showing its share of the folder being shown"
        }
    }

    var width: CGFloat {
        switch self {
        case .name: return 320
        case .kind: return 120
        case .modified: return 100
        case .size: return 150
        }
    }
}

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
        for kind in FileColumn.allCases {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(kind.rawValue))
            column.title = kind.title
            column.headerToolTip = kind.toolTip
            column.width = kind.width
            column.minWidth = kind == .name ? 140 : 70
            column.resizingMask = kind == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            // The first click on a text column sorts A to Z; on dates and sizes, largest first.
            column.sortDescriptorPrototype = NSSortDescriptor(
                key: kind.rawValue, ascending: kind == .name || kind == .kind
            )
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.style = .inset
        outline.usesAlternatingRowBackgroundColors = true
        outline.rowHeight = 24
        outline.indentationPerLevel = 14
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.allowsColumnReordering = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.doubleAction = #selector(Coordinator.zoomIntoClickedRow(_:))
        outline.menu = NSMenu()
        outline.menu?.delegate = context.coordinator
        outline.sortDescriptors = [context.coordinator.sortDescriptor]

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
                    // Fits the name column to the space the fixed columns leave.
                    outline.sizeToFit()
                    outline.window?.makeFirstResponder(outline)
                }
            }
        }
        coordinator.syncSelection(to: appState.selectedNode)
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var appState: AppState
        var root: FileNode?
        var generation = 0
        weak var outlineView: NSOutlineView?
        /// Largest first is the view a disk-usage tool is opened for.
        private(set) var sortDescriptor = NSSortDescriptor(key: FileColumn.size.rawValue, ascending: false)
        private var isSyncingSelection = false
        private var expandedNodes: Set<ObjectIdentifier> = []
        /// Each folder's rows in the chosen order, kept until the tree or the order changes.
        private var sortedChildren: [ObjectIdentifier: (folder: FileNode, rows: [FileNode])] = [:]
        private var lastRowRebuild: TimeInterval = 0
        private var hasPendingRebuild = false

        init(appState: AppState) {
            self.appState = appState
        }

        private func node(for item: Any?) -> FileNode? {
            item == nil ? root : item as? FileNode
        }

        private func children(of item: Any?) -> [FileNode] {
            guard let node = node(for: item) else { return [] }
            if let shown = sortedChildren[node.id] { return shown.rows }
            let rows = sorted(node.children)
            sortedChildren[node.id] = (node, rows)
            return rows
        }

        private func sorted(_ nodes: [FileNode]) -> [FileNode] {
            let column = sortDescriptor.key.flatMap(FileColumn.init(rawValue:)) ?? .size
            return FileOutlineView.sorted(nodes, by: column, ascending: sortDescriptor.ascending)
        }

        /// Rebuilding rows costs a full layout pass. A scan reports several times a second,
        /// so most reports only refresh the cells on screen, and rows are reordered at a
        /// calmer pace until the scan's final report.
        @MainActor
        func reload(root: FileNode, generation: Int, rootChanged: Bool, sortChanged: Bool = false) {
            self.root = root
            self.generation = generation
            guard let outlineView else { return }
            if !rootChanged && !sortChanged {
                let now = ProcessInfo.processInfo.systemUptime
                let mayReorder = !appState.isScanning || now - lastRowRebuild >= 1
                let rowsChanged = mayReorder && sortedChildren.values.contains { shown in
                    !sorted(shown.folder.children).elementsEqual(shown.rows, by: ===)
                }
                guard rowsChanged else {
                    refreshVisibleCells(in: outlineView)
                    // Reports can pause, for example behind a macOS permission prompt, so a
                    // postponed reorder is retried without waiting for the next one.
                    if !mayReorder && !hasPendingRebuild {
                        hasPendingRebuild = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                            guard let self else { return }
                            self.hasPendingRebuild = false
                            if let root = self.root { self.reload(root: root, generation: self.generation, rootChanged: false) }
                        }
                    }
                    return
                }
            }
            lastRowRebuild = ProcessInfo.processInfo.systemUptime
            let previousExpanded = rootChanged ? [] : expandedNodes
            expandedNodes.removeAll()
            sortedChildren.removeAll(keepingCapacity: true)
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
            let selectedRows = appState.selectedNodes.map { outlineView.row(forItem: $0) }.filter { $0 >= 0 }
            outlineView.selectRowIndexes(IndexSet(selectedRows), byExtendingSelection: false)
        }

        @MainActor
        private func refreshVisibleCells(in outlineView: NSOutlineView) {
            let columns = outlineView.tableColumns.map { FileColumn(rawValue: $0.identifier.rawValue) }
            outlineView.enumerateAvailableRowViews { rowView, row in
                guard let node = outlineView.item(atRow: row) as? FileNode else { return }
                for (index, column) in columns.enumerated() {
                    guard let column, let cell = rowView.view(atColumn: index) as? FileCellView else { continue }
                    cell.configure(node: node, column: column, appState: appState)
                }
            }
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            children(of: item).count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            children(of: item)[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? FileNode else { return false }
            return !node.children.isEmpty || (node.canInspectContents && !node.hasLoadedContents)
        }

        func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let descriptor = outlineView.sortDescriptors.first else { return }
            sortDescriptor = descriptor
            if let root { reload(root: root, generation: generation, rootChanged: false, sortChanged: true) }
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
            guard let node = item as? FileNode, let identifier = tableColumn?.identifier,
                  let column = FileColumn(rawValue: identifier.rawValue) else { return nil }
            let cell = outlineView.makeView(withIdentifier: identifier, owner: nil) as? FileCellView
                ?? FileCellView(identifier: identifier)
            cell.configure(node: node, column: column, appState: appState)
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
            (item as? FileNode)?.displayName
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

        // MARK: Context menu

        private var clickedNode: FileNode? {
            guard let outlineView, outlineView.clickedRow >= 0 else { return nil }
            return outlineView.item(atRow: outlineView.clickedRow) as? FileNode
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let node = clickedNode, !node.isSpecialItem else { return }
            func add(_ title: String, _ action: Selector) {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            add("Show in Finder", #selector(showClickedInFinder))
            add("Copy Path", #selector(copyClickedPath))
            if node.isDirectory {
                add("Open in Terminal", #selector(openClickedInTerminal))
                if node.canInspectContents { add("Zoom Into", #selector(zoomIntoClickedRow(_:))) }
            }
            if appState.canMoveItemsToTrash {
                menu.addItem(.separator())
                add("Move to Trash", #selector(moveClickedToTrash))
            }
        }

        @objc private func showClickedInFinder() {
            clickedNode.map(FileNodeActions.showInFinder)
        }

        @objc private func copyClickedPath() {
            clickedNode.map(FileNodeActions.copyPath)
        }

        @objc private func openClickedInTerminal() {
            if let node = clickedNode { FileNodeActions.openInTerminal(node.url) }
        }

        @objc private func moveClickedToTrash() {
            guard let node = clickedNode else { return }
            MainActor.assumeIsolated { appState.moveToTrash(node) }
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

    /// Rows that are not files or folders keep their place in the size ranking and
    /// otherwise follow the real items. The row combining small items is always last.
    static func sorted(_ nodes: [FileNode], by column: FileColumn, ascending: Bool) -> [FileNode] {
        func rank(_ node: FileNode) -> Int {
            if node.type == .summary { return 2 }
            return node.isSpecialItem && column != .size ? 1 : 0
        }
        return nodes.sorted { first, second in
            if rank(first) != rank(second) { return rank(first) < rank(second) }
            let order: ComparisonResult
            switch column {
            case .name:
                order = .orderedSame
            case .kind:
                order = first.kindName.localizedStandardCompare(second.kindName)
            case .modified:
                let dates = (first.measuredEntry?.modificationDate ?? .distantPast,
                             second.measuredEntry?.modificationDate ?? .distantPast)
                order = dates.0 == dates.1 ? .orderedSame : dates.0 < dates.1 ? .orderedAscending : .orderedDescending
            case .size:
                order = first.size == second.size ? .orderedSame
                    : first.size < second.size ? .orderedAscending : .orderedDescending
            }
            if order == .orderedSame {
                let names = first.displayName.localizedStandardCompare(second.displayName)
                return column == .name && !ascending ? names == .orderedDescending : names == .orderedAscending
            }
            return order == (ascending ? .orderedAscending : .orderedDescending)
        }
    }
}

/// One native cell per column. The list is rebuilt several times a second while a
/// scan runs, so cells stay plain AppKit views that are cheap to reuse.
private final class FileCellView: NSTableCellView {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        return formatter
    }()

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    /// The real location of a folder shown under a friendly name.
    private let detail = NSTextField(labelWithString: "")
    private let noteIcon = NSImageView()
    private let noteLabel = NSTextField(labelWithString: "")
    private let bar = SizeBarView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .tertiaryLabelColor
        detail.lineBreakMode = .byTruncatingHead
        detail.setContentHuggingPriority(.init(249), for: .horizontal)
        detail.setContentCompressionResistancePriority(.init(249), for: .horizontal)
        label.setContentHuggingPriority(.init(251), for: .horizontal)
        noteLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noteLabel.textColor = .secondaryLabelColor
        noteIcon.contentTintColor = .secondaryLabelColor

        let stack = NSStackView(views: [icon, label, detail, noteIcon, noteLabel, bar])
        stack.distribution = .fill
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            bar.widthAnchor.constraint(equalToConstant: 60),
            bar.heightAnchor.constraint(equalToConstant: 8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @MainActor
    func configure(node: FileNode, column: FileColumn, appState: AppState) {
        icon.isHidden = column != .name
        bar.isHidden = column != .size
        noteIcon.isHidden = true
        noteLabel.isHidden = true
        detail.isHidden = column != .name
        detail.stringValue = ""
        label.textColor = column == .name ? .labelColor : .secondaryLabelColor
        label.alignment = column == .size ? .right : .left
        label.font = column == .size
            ? .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            : .systemFont(ofSize: NSFont.systemFontSize)
        label.toolTip = node.specialItemHelp

        switch column {
        case .name:
            icon.image = node.icon
            label.stringValue = node.displayName
            if node.friendlyName != nil {
                detail.stringValue = (node.url.path as NSString).abbreviatingWithTildeInPath
                label.toolTip = node.url.path
                detail.toolTip = node.url.path
            }
            if let note = node.coverageNote {
                if let symbol = note.symbol {
                    noteIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: note.text)
                    noteIcon.toolTip = note.help
                    noteIcon.isHidden = false
                } else {
                    noteLabel.stringValue = note.text
                    noteLabel.toolTip = note.help
                    noteLabel.isHidden = false
                }
            }
        case .kind:
            label.stringValue = node.kindName
        case .modified:
            if let date = node.measuredEntry?.modificationDate, !node.isSpecialItem {
                label.stringValue = Self.dateFormatter.string(from: date)
                label.toolTip = "Last modified: \(date.formatted(date: .abbreviated, time: .shortened))"
            } else {
                label.stringValue = ""
            }
        case .size:
            label.stringValue = FileSizeFormatter.string(from: node.size)
            if !node.isSpecialItem {
                let basis = appState.scanUsesAllocatedSize
                    ? "Allocated size attributed to this item. Shared data can reduce the space recovered from deletion."
                    : "Logical size before filesystem allocation, compression, or sharing."
                label.toolTip = node.isSizeIncomplete && !node.wasMeasurementStopped
                    ? basis + " Contents macOS did not allow reading are not included."
                    : basis
            }
            let total = appState.displayRoot?.size ?? node.size
            bar.fraction = total > 0 ? CGFloat(node.size) / CGFloat(total) : 0
            bar.color = NSColor(appState.color(for: node.kindName))
        }
    }
}

private final class SizeBarView: NSView {
    var fraction: CGFloat = 0 { didSet { needsDisplay = true } }
    var color = NSColor.controlAccentColor { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).addClip()
        NSColor.gray.withAlphaComponent(0.2).setFill()
        bounds.fill()
        color.setFill()
        NSRect(x: 0, y: 0, width: bounds.width * min(1, fraction), height: bounds.height).fill()
    }
}

// MARK: - Row notes

/// Something different about how one row was measured.
struct CoverageNote {
    let symbol: String?
    let text: String
    let help: String
}

extension FileNode {
    /// Only the row where the difference arises carries a note. A folder that merely
    /// contains an unreadable folder keeps a plain row.
    var coverageNote: CoverageNote? {
        if measuredEntry?.isDataless == true {
            return CoverageNote(
                symbol: "icloud", text: "Online only",
                help: isDirectory ? "Online only. Contents were skipped." : "Online only. Size is based on available metadata."
            )
        } else if isUnreadable {
            return CoverageNote(
                symbol: "lock", text: "Could not be read",
                help: "macOS did not allow reading this folder, so its contents are not included."
            )
        } else if isSizePending {
            return CoverageNote(
                symbol: nil, text: "measuring…",
                help: "Measured so far. The total may increase as scanning continues."
            )
        } else if wasMeasurementStopped {
            return CoverageNote(
                symbol: nil, text: "not finished",
                help: "Scanning stopped before this folder was fully measured. Open it to finish measuring."
            )
        }
        return nil
    }

    /// Explains the rows that stand for space rather than for a file or folder.
    var specialItemHelp: String? {
        switch type {
        case .regular:
            return nil
        case .freeSpace:
            return "Available space reported by macOS."
        case .systemVolumes:
            return "Separate macOS volumes that share this disk's space: virtual memory swap files, boot files, and downloaded updates. macOS manages them."
        case .unscannedSpace:
            return "Space in use that the scan could not attribute to a folder: folders macOS did not allow Disk Inventory X-Ray to read, local Time Machine snapshots, and the Recovery volume. With Full Disk Access, protected folders appear in the results."
        case .otherSpace:
            return "Space in use outside the files a scan can see, such as local snapshots and filesystem bookkeeping."
        case .summary, .incompleteSummary:
            return "Smaller items in this folder, combined into one row."
        }
    }
}

struct CoverageBadge: View {
    let node: FileNode

    var body: some View {
        if let note = node.coverageNote {
            Group {
                if let symbol = note.symbol {
                    Image(systemName: symbol).accessibilityLabel(note.text)
                } else {
                    Text(note.text).font(.caption)
                }
            }
            .foregroundStyle(.secondary)
            .help(note.help)
        }
    }
}

// MARK: - Actions

/// What can be done with one item, shared by the list's menu and the treemap's.
enum FileNodeActions {
    static func showInFinder(_ node: FileNode) {
        NSWorkspace.shared.selectFile(node.url.path, inFileViewerRootedAtPath: "")
    }

    static func copyPath(_ node: FileNode) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(node.url.path, forType: .string)
    }

    static func openInTerminal(_ directory: URL) {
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

    private static func openInAppleTerminal(_ directory: URL) {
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

struct FileNodeContextMenu: View {
    let node: FileNode
    let zoomAction: (() -> Void)?
    let trashAction: (() -> Void)?

    var body: some View {
        Button("Show in Finder") { FileNodeActions.showInFinder(node) }
            .disabled(node.isSpecialItem)

        Button("Copy Path") { FileNodeActions.copyPath(node) }
            .disabled(node.isSpecialItem)

        if node.isDirectory {
            Button("Open in Terminal") { FileNodeActions.openInTerminal(node.url) }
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
