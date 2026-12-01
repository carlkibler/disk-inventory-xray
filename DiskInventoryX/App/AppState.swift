//
//  AppState.swift
//  DiskInventoryX
//
//  Global application state management
//

import SwiftUI
import Combine

@MainActor
class AppState: ObservableObject {
    // MARK: - Published Properties

    @Published var rootNode: FileNode?
    @Published var zoomedNode: FileNode?
    @Published var selectedNode: FileNode?
    @Published var selectedNodes: Set<FileNode> = []
    @Published var zoomStack: [FileNode] = []

    @Published var isScanning = false
    @Published var scanProgress: ScanProgress?
    @Published var isInspecting = false
    @Published var scanDiagnosticReport: String?
    @Published private var isMovingItemsToTrash = false
    /// Bumped whenever the tree changes in place (sizes resolved, items trashed) so views
    /// that cache layout or rows know to rebuild.
    @Published var treeGeneration = 0
    @Published var errorMessage: String?
    @Published var trashProtectionMessage: String?
    @Published var pendingTrashNodes: [FileNode] = []

    /// Items the last scan could not read. Their contents are missing from the sizes.
    @Published var unreadableItemCount = 0
    @Published var trashUsage = TrashUsage.measuring
    /// Bumped when the Trash contents change so its size is measured again.
    @Published var trashGeneration = 0
    @Published private(set) var isEmptyingTrash = false

    @Published var kindStatistics: [FileKindStatistic] = []
    @Published var selectedKind: String?
    @Published var showTreeMap = false

    // MARK: - Settings

    @AppStorage("showPhysicalSize") var showPhysicalSize = true
    @AppStorage("showPackageContents") var showPackageContents = false
    @AppStorage("ignoreCreatorCodes") var ignoreCreatorCodes = true
    @AppStorage("showFreeSpace") var showFreeSpace = true
    @AppStorage("showOtherSpace") var showOtherSpace = true
    @AppStorage("scanDiagnosticsEnabled") var scanDiagnosticsEnabled = false

    // MARK: - Private

    private var scanner: ProgressiveUsageScan?
    private var inspectionScanner: ProgressiveUsageScan?
    private var latestScopedScan: ProgressiveUsageScan?
    private var activeScanToken = UUID()
    private var inspectionTask: Task<Void, Never>?
    private var requestedInspection: URL?
    private var nodesByPath: [String: FileNode] = [:]
    private var deferredMeasurements: [FileNode: UsageScanRow] = [:]
    private var scannedVolumeURL: URL?
    private var trashChangedSinceScan = false
    private(set) var scanUsesAllocatedSize = true
    private var scanShowsPackageContents = false
    private var colorAssigner = FileKindColorAssigner()

    // MARK: - Computed Properties

    var displayRoot: FileNode? {
        zoomedNode ?? rootNode
    }

    var canMoveItemsToTrash: Bool {
        !isScanning && !isInspecting && !isMovingItemsToTrash
    }

    // MARK: - Actions

    func showOpenPanel() {
        guard !isMovingItemsToTrash else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Select a folder to analyze disk usage"
        panel.prompt = "Analyze"

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await scan(url: url)
            }
        }
    }

    func scan(url: URL) async {
        guard !isMovingItemsToTrash else { return }
        let previousScanners = [scanner, inspectionScanner].compactMap { $0 }
        let token = UUID()
        activeScanToken = token
        inspectionTask?.cancel()
        inspectionTask = nil
        inspectionScanner = nil
        latestScopedScan = nil
        deferredMeasurements.removeAll()
        requestedInspection = nil
        isInspecting = false
        isScanning = true
        scanProgress = ScanProgress(filesScanned: 0, foldersScanned: 0)
        scanDiagnosticReport = nil
        trashChangedSinceScan = false
        unreadableItemCount = 0
        errorMessage = nil
        rootNode = nil
        nodesByPath.removeAll()
        zoomedNode = nil
        zoomStack = []
        selectedNode = nil
        selectedNodes = []
        kindStatistics = []
        scannedVolumeURL = url
        scanUsesAllocatedSize = showPhysicalSize
        scanShowsPackageContents = showPackageContents

        let newScanner = ProgressiveUsageScan(
            url: url,
            usePhysicalSize: scanUsesAllocatedSize,
            showPackageContents: scanShowsPackageContents,
            diagnosticsEnabled: scanDiagnosticsEnabled
        )
        scanner = newScanner
        for previousScanner in previousScanners {
            await previousScanner.cancel()
        }
        guard activeScanToken == token else { return }

        do {
            try await newScanner.run { [weak self] update in
                guard let self, self.activeScanToken == token else { return }
                self.apply(update)
                self.unreadableItemCount = update.unreadableItems
                self.scanProgress = ScanProgress(
                    filesScanned: update.filesVisited,
                    foldersScanned: update.directoriesVisited
                )
            }
        } catch is CancellationError {
        } catch {
            guard activeScanToken == token else { return }
            errorMessage = error.localizedDescription
        }

        guard activeScanToken == token else { return }
        isScanning = false
        applyDeferredMeasurements()
        updateVolumeSpaceItems()
        calculateStatistics(for: rootNode)
        treeGeneration += 1
        startRequestedInspection()
    }

    func stopScan() {
        guard isScanning || isInspecting else { return }
        let currentScanners = [scanner, inspectionScanner].compactMap { $0 }
        activeScanToken = UUID()
        // Give subsequent folder opens a fresh measurement context. The last visible
        // snapshot stays readable even after its producing task has been stopped.
        scanner = nil
        inspectionScanner = nil
        latestScopedScan = nil
        inspectionTask?.cancel()
        inspectionTask = nil
        requestedInspection = nil
        isScanning = false
        isInspecting = false
        applyDeferredMeasurements()
        for node in nodesByPath.values where node.isSizePending {
            node.isSizePending = false
            node.isSizeIncomplete = true
            node.wasMeasurementStopped = true
        }
        updateVolumeSpaceItems()
        calculateStatistics(for: rootNode)
        treeGeneration += 1
        Task {
            for currentScanner in currentScanners {
                await currentScanner.cancel()
            }
        }
    }

    func inspect(_ node: FileNode) {
        guard node.canInspectContents, !node.isSpecialItem, !isMovingItemsToTrash,
              nodesByPath[node.url.path] === node else { return }
        guard isScanning || !node.hasLoadedContents || node.wasMeasurementStopped else { return }
        if isScanning, let scanner {
            let token = activeScanToken
            Task { [weak self] in
                let handled = await scanner.prioritize(node.url)
                guard !handled, let self, self.activeScanToken == token else { return }
                self.requestedInspection = node.url
                self.startRequestedInspection()
            }
        } else {
            requestedInspection = node.url
            startRequestedInspection()
        }
    }

    private func startRequestedInspection() {
        guard inspectionTask == nil, let url = requestedInspection else { return }
        requestedInspection = nil
        guard let node = nodesByPath[url.path], !node.hasLoadedContents || node.wasMeasurementStopped else { return }
        isInspecting = true
        let token = activeScanToken
        inspectionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.loadContents(of: node, token: token)
            } catch is CancellationError {
            } catch {
                guard self.activeScanToken == token else { return }
                node.isSizePending = false
                node.isSizeIncomplete = true
                node.hasLoadedContents = true
                self.errorMessage = error.localizedDescription
            }
            guard self.activeScanToken == token else { return }
            self.inspectionTask = nil
            self.inspectionScanner = nil
            self.isInspecting = false
            self.calculateStatistics(for: self.rootNode)
            self.updateVolumeSpaceItems()
            self.treeGeneration += 1
            self.startRequestedInspection()
        }
    }

    private func loadContents(of node: FileNode, token: UUID) async throws {
        // Only a folder whose measurement was stopped has to be walked again. Unreadable
        // contents stay unreadable, so a repeat scan would return the same breakdown.
        for existing in [latestScopedScan, scanner].compactMap({ $0 }) where !node.wasMeasurementStopped {
            do {
                try await existing.inspect(node.url) { [weak self] update in
                    guard let self, self.activeScanToken == token else { return }
                    self.apply(update, includeReport: false)
                }
                return
            } catch UsageScanError.folderUnavailable {
                // A completed measurement may have fallen out of the breakdown cache.
            }
        }
        guard activeScanToken == token else { return }
        try Task.checkCancellation()
        let scoped = ProgressiveUsageScan(
            url: node.url, usePhysicalSize: scanUsesAllocatedSize,
            showPackageContents: scanShowsPackageContents, diagnosticsEnabled: scanDiagnosticsEnabled
        )
        inspectionScanner = scoped
        let startedAt = ProcessInfo.processInfo.systemUptime
        let previousReport = scanDiagnosticReport
        try await scoped.run { [weak self] update in
            guard let self, self.activeScanToken == token else { return }
            let previousSize = node.size
            let previousPending = node.isSizePending
            self.apply(update, includeReport: previousReport == nil)
            if update.isFinished {
                self.latestScopedScan = scoped
                if let row = update.folders.first(where: { $0.folder.entry.path == node.url.path })?.folder {
                    node.size = previousSize
                    if self.isScanning {
                        self.deferredMeasurements[node] = row
                        node.isSizePending = previousPending
                    } else {
                        self.mergeMeasurement(row, for: node)
                    }
                }
                if let previousReport, let diagnostic = update.diagnostics {
                    let firstRows = diagnostic.timeToFirstRows.map { String(format: "%.3f s", $0) } ?? "none"
                    let duration = ProcessInfo.processInfo.systemUptime - startedAt
                    self.scanDiagnosticReport = previousReport.components(separatedBy: "\n\nLatest folder inspection").first
                        .map { $0 + "\n\nLatest folder inspection\nFirst rows: \(firstRows)\nElapsed: \(String(format: "%.3f s", duration))" }
                }
            } else {
                // The parent still includes the original contribution until this
                // focused measurement has finished, even as child rows arrive.
                node.size = previousSize
            }
        }
    }

    private func applyDeferredMeasurements() {
        for (node, row) in deferredMeasurements.sorted(by: {
            $0.key.url.pathComponents.count < $1.key.url.pathComponents.count
        }) {
            mergeMeasurement(row, for: node)
        }
        deferredMeasurements.removeAll()
    }

    private func mergeMeasurement(_ row: UsageScanRow, for node: FileNode) {
        guard nodesByPath[node.url.path] === node else { return }
        let previousSize = node.size
        updateNode(node, from: row)
        replaceContribution(from: node.parent, old: previousSize, new: node.size)
        var ancestor = node.parent
        while let folder = ancestor {
            if node.isSizeIncomplete { folder.isSizeIncomplete = true }
            if node.isScanExcluded { folder.isScanExcluded = true }
            ancestor = folder.parent
        }
    }

    private func apply(_ update: UsageScanUpdate, includeReport: Bool = true) {
        if includeReport, let diagnostics = update.diagnostics {
            scanDiagnosticReport = diagnostics.report
        }
        guard !update.folders.isEmpty else { return }

        let folders = update.folders.sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }
        if rootNode == nil, let first = folders.first {
            let root = makeNode(for: first.folder)
            rootNode = root
            nodesByPath[root.url.path] = root
        }
        for snapshot in folders {
            guard let folder = nodesByPath[snapshot.url.path] else { continue }
            updateNode(folder, from: snapshot.folder)
            folder.hasLoadedContents = snapshot.isEnumerated
            let existingChildren = folder.children
            var items: [FileNode] = []
            for row in snapshot.children {
                let path = row.entry.url.path
                let child: FileNode
                if let existing = nodesByPath[path],
                   existing.isDirectory == row.entry.isDirectory, existing.isPackage == row.entry.isPackage {
                    child = existing
                } else {
                    child = makeNode(for: row)
                }
                updateNode(child, from: row)
                child.parent = folder
                nodesByPath[path] = child
                items.append(child)
            }
            let kept = Set(items)
            for child in existingChildren where !child.isSpecialItem && !kept.contains(child) {
                forget(child)
            }
            if snapshot.omittedCount > 0 {
                let summary = FileNode(
                    url: folder.url.appendingPathComponent("<Other items>"),
                    name: "Other items (\(snapshot.omittedCount.formatted()))",
                    size: snapshot.omittedBytes,
                    type: .summary
                )
                summary.parent = folder
                items.append(summary)
            }
            folder.children = items
        }
        if let node = selectedNode, !node.isSpecialItem, nodesByPath[node.url.path] !== node {
            selectedNode = nil
        }
        if let zoomedNode, nodesByPath[zoomedNode.url.path] !== zoomedNode {
            zoomStack.removeAll { nodesByPath[$0.url.path] !== $0 }
            zoomOut()
        }
        selectedNodes = Set(selectedNodes.filter { !$0.isSpecialItem && nodesByPath[$0.url.path] === $0 })
        treeGeneration += 1
    }

    private func makeNode(for row: UsageScanRow) -> FileNode {
        FileNode(
            url: row.entry.url,
            name: row.entry.name,
            isDirectory: row.entry.isDirectory,
            isPackage: row.entry.isPackage
        )
    }

    private func updateNode(_ node: FileNode, from row: UsageScanRow) {
        node.size = row.bytes
        node.measuredEntry = row.entry
        node.canInspectContents = row.entry.canInspect
        node.isSizePending = row.coverage == .measuring
        node.isSizeIncomplete = row.coverage.isMissingContents
        node.isUnreadable = row.coverage == .unreadable
        node.wasMeasurementStopped = false
        node.isScanExcluded = row.coverage == .excluded
    }

    private func forget(_ node: FileNode) {
        if nodesByPath[node.url.path] === node {
            nodesByPath.removeValue(forKey: node.url.path)
        }
        for child in node.children where !child.isSpecialItem {
            forget(child)
        }
        node.parent = nil
    }

    private func replaceContribution(from parent: FileNode?, old: UInt64, new: UInt64) {
        var ancestor = parent
        while let folder = ancestor {
            let otherBytes = folder.size - min(folder.size, old)
            let (total, overflow) = otherBytes.addingReportingOverflow(new)
            folder.size = overflow ? .max : total
            folder.children.sort { $0.size > $1.size }
            ancestor = folder.parent
        }
    }

    // MARK: - Trash and access

    /// Full Disk Access is the only way to list this folder, so listing it is the probe.
    /// A change to it only takes effect when the app is reopened, so one probe is enough.
    private(set) lazy var hasFullDiskAccess: Bool = {
        let protected = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.TCC", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: protected.path)) != nil
    }()

    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    private var trashURL: URL? {
        try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
    }

    func refreshTrashUsage() async {
        guard let path = trashURL?.standardizedFileURL.path else {
            trashUsage = .unavailable
            return
        }
        // A scan that just measured the Trash already has the answer. Walk it only otherwise.
        if !trashChangedSinceScan, scanUsesAllocatedSize, let node = nodesByPath[path],
           !node.isSizePending, !node.wasMeasurementStopped {
            trashUsage = node.isUnreadable ? .unavailable : .measured(node.size)
            return
        }
        let scan = ProgressiveUsageScan(
            url: URL(fileURLWithPath: path, isDirectory: true), usePhysicalSize: true,
            showPackageContents: false, diagnosticsEnabled: false
        )
        do {
            try await scan.run { [weak self] update in
                guard update.isFinished, let trash = update.folders.first(where: { $0.url.path == path })?.folder else { return }
                self?.trashUsage = trash.coverage == .unreadable ? .unavailable : .measured(trash.bytes)
            }
        } catch is CancellationError {
        } catch {
            trashUsage = .unavailable
        }
    }

    func openTrashInFinder() {
        guard let trashURL else { return }
        NSWorkspace.shared.open(trashURL)
    }

    /// Finder does the erasing, so every volume's Trash and items in use are handled
    /// the same way as its own Empty Trash command.
    func emptyTrash() {
        guard !isEmptyingTrash else { return }
        isEmptyingTrash = true
        Task {
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                var error: NSDictionary?
                NSAppleScript(source: """
                    with timeout of 3600 seconds
                        tell application "Finder" to empty trash
                    end timeout
                    """)?.executeAndReturnError(&error)
                guard let error else { return nil }
                switch error[NSAppleScript.errorNumber] as? Int {
                case -128: return nil // Cancelled in Finder's own warning.
                case -1743: return "Allow Disk Inventory X-Ray to control Finder in System Settings > Privacy & Security > Automation, then try again."
                default: return error[NSAppleScript.errorMessage] as? String ?? "Finder could not empty the Trash."
                }
            }.value
            isEmptyingTrash = false
            if let failure { errorMessage = failure }
            trashChangedSinceScan = true
            trashGeneration += 1
            updateVolumeSpaceItems()
            treeGeneration += 1
        }
    }

    func copyScanDiagnostics() {
        guard let scanDiagnosticReport else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(scanDiagnosticReport, forType: .string)
    }

    func scanPreset(url: URL) async {
        await scan(url: url)
    }

    func refresh() async {
        guard let root = rootNode else { return }
        await scan(url: root.url)
    }

    func zoomIn() {
        guard let selected = selectedNode, selected !== displayRoot,
              nodesByPath[selected.url.path] === selected,
              selected.canInspectContents || (selected.isDirectory && !selected.children.isEmpty) else { return }

        if let current = zoomedNode {
            zoomStack.append(current)
        } else if let root = rootNode {
            zoomStack.append(root)
        }

        zoomedNode = selected
        inspect(selected)
    }

    func zoomOut() {
        guard !zoomStack.isEmpty else { return }
        zoomedNode = zoomStack.removeLast()

        if zoomedNode === rootNode {
            zoomedNode = nil
        }
    }

    func zoomToRoot() {
        zoomedNode = nil
        zoomStack = []
    }

    func requestMoveSelectedToTrash() {
        let nodes = selectedNodes.isEmpty ? [selectedNode].compactMap { $0 } : Array(selectedNodes)
        requestMoveToTrash(nodes)
    }

    func requestMoveToTrash(_ nodes: [FileNode]) {
        guard canMoveItemsToTrash else { return }
        let candidates = nodes
            .filter { !$0.isSpecialItem && nodesByPath[$0.url.path] === $0 }
            .sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }
        var nodes: [FileNode] = []
        for candidate in candidates {
            let path = candidate.url.standardizedFileURL.path
            if !nodes.contains(where: {
                let parentPath = $0.url.standardizedFileURL.path
                return path.hasPrefix(parentPath + "/")
            }) {
                nodes.append(candidate)
            }
        }
        guard !nodes.isEmpty else { return }
        if let protectedNode = nodes.first(where: {
            isProtectedFromTrash($0.url, isDirectory: $0.isDirectory)
        }) {
            trashProtectionMessage = "\(protectedNode.name) is a top-level or system folder. Removing it here is too dangerous, so Disk Inventory X-Ray will not enable that action."
            return
        }

        // Confirm batches, online-only items, and folders whose loss may only
        // become apparent when another application needs them.
        if nodes.count == 1, nodes[0].measuredEntry?.isDataless != true,
           !needsTrashConfirmation(nodes[0].url, isDirectory: nodes[0].isDirectory) {
            performMoveToTrash(nodes)
            return
        }
        pendingTrashNodes = nodes.sorted { $0.displayPath < $1.displayPath }
    }

    func confirmMoveToTrash() {
        let nodes = pendingTrashNodes
        pendingTrashNodes = []
        performMoveToTrash(nodes)
    }

    private func performMoveToTrash(_ nodes: [FileNode]) {
        guard canMoveItemsToTrash, !nodes.isEmpty,
              nodes.allSatisfy({ $0 !== rootNode && nodesByPath[$0.url.path] === $0 }) else { return }
        let nextSelection = nextSelection(afterDeleting: Set(nodes))
        let entries = nodes.compactMap(\.measuredEntry)
        guard entries.count == nodes.count else { return }
        isMovingItemsToTrash = true

        Task {
            let result = await Task.detached(priority: .utility) { () -> (moved: Int, error: String?) in
                var moved = 0
                for entry in entries {
                    guard entry.stillIdentifiesSameItem() else {
                        return (moved, "“\(entry.name)” changed since it was scanned. Refresh the scan before moving it to the Trash.")
                    }
                    do {
                        try FileManager.default.trashItem(at: entry.url, resultingItemURL: nil)
                        moved += 1
                    } catch {
                        return (moved, error.localizedDescription)
                    }
                }
                return (moved, nil)
            }.value
            if result.moved > 0 {
                // Retained breakdowns stay usable: the only ones naming a moved item belong
                // to its ancestors, whose rows are already loaded and are adjusted here.
                trashChangedSinceScan = true
                trashGeneration += 1
                for node in nodes.prefix(result.moved) {
                    let parent = node.parent
                    parent?.children.removeAll { $0 === node }
                    replaceContribution(from: parent, old: node.size, new: 0)
                    forget(node)
                }
                if let zoomedNode, nodesByPath[zoomedNode.url.path] !== zoomedNode {
                    zoomToRoot()
                }
                zoomStack.removeAll { nodesByPath[$0.url.path] !== $0 }
                selectedNode = nextSelection
                selectedNodes = nextSelection.map { [$0] } ?? []
                calculateStatistics(for: rootNode)
                updateVolumeSpaceItems()
                treeGeneration += 1
            }
            isMovingItemsToTrash = false
            if let error = result.error {
                errorMessage = error
            }
        }
    }

    func cancelMoveToTrash() {
        pendingTrashNodes = []
    }

    func nextSelection(afterDeleting nodes: Set<FileNode>) -> FileNode? {
        guard let anchor = nodes.first, let parent = anchor.parent,
              let index = parent.children.firstIndex(where: { $0 === anchor }) else {
            return nil
        }

        if let next = parent.children[index...].first(where: { !nodes.contains($0) }) {
            return next
        }
        return parent.children[..<index].last(where: { !nodes.contains($0) })
    }

    func moveToTrash(_ node: FileNode) {
        requestMoveToTrash([node])
    }

    func isProtectedFromTrash(_ url: URL, isDirectory: Bool) -> Bool {
        guard isDirectory else { return false }

        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let path = resolvedURL.path
        let parentPath = resolvedURL.deletingLastPathComponent().path
        let homePath = FileManager.default.homeDirectoryForCurrentUser
            .standardizedFileURL.resolvingSymlinksInPath().path

        if path == homePath || parentPath == "/" || parentPath == "/Users" || parentPath == "/Volumes" {
            return true
        }

        let protectedTrees = [
            "/System", "/Library", "/bin", "/sbin", "/usr", "/private",
            "/etc", "/tmp", "/var"
        ]
        if protectedTrees.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            return true
        }

        // ~/Library and its immediate children (Caches, Application Support, ...) stay
        // put; folders inside them are fair game for cleanup, with confirmation.
        let libraryPath = homePath + "/Library"
        if path == libraryPath || parentPath == libraryPath {
            return true
        }

        let protectedHomeFolders = [
            "Applications", "Desktop", "Documents", "Downloads", "Movies",
            "Music", "Pictures", "Public"
        ].map { homePath + "/" + $0 }
        return protectedHomeFolders.contains(path)
    }

    /// Folders that are easy to trash by accident and painful to discover missing:
    /// anything inside ~/Library, hidden config folders in the home directory, and
    /// other folders sitting directly in the home directory.
    func needsTrashConfirmation(_ url: URL, isDirectory: Bool) -> Bool {
        guard isDirectory else { return false }

        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let path = resolvedURL.path
        let parentPath = resolvedURL.deletingLastPathComponent().path
        let homePath = FileManager.default.homeDirectoryForCurrentUser
            .standardizedFileURL.resolvingSymlinksInPath().path

        if path.hasPrefix(homePath + "/Library/") {
            return true
        }
        if parentPath == homePath {
            return true
        }
        let hiddenHomeFolders = resolvedURL.pathComponents.dropFirst(
            URL(fileURLWithPath: homePath).pathComponents.count
        )
        return hiddenHomeFolders.first?.hasPrefix(".") == true
    }

    func color(for kindName: String) -> Color {
        colorAssigner.color(for: kindName)
    }

    func unscannedSize(total: UInt64, free: UInt64, scanned: UInt64) -> UInt64 {
        let used = total > free ? total - free : 0
        return used > scanned ? used - scanned : 0
    }

    // MARK: - Private Methods

    /// Walks the tree on the main actor. Background sizing also writes on the main actor,
    /// so this never observes a half-applied batch. One pass per scan is cheap enough.
    private func calculateStatistics(for root: FileNode?) {
        guard let root else {
            kindStatistics = []
            return
        }

        var result: [String: (count: Int, size: UInt64)] = [:]
        var stack: [FileNode] = [root]
        while let node = stack.popLast() {
            if !node.isDirectory && !node.isSpecialItem {
                let kind = node.kindName
                var stat = result[kind] ?? (count: 0, size: 0)
                stat.count += 1
                stat.size += node.size
                result[kind] = stat
            }
            stack.append(contentsOf: node.children)
        }

        kindStatistics = result.map { kind, stat in
            FileKindStatistic(
                kindName: kind,
                count: stat.count,
                totalSize: stat.size,
                color: colorAssigner.color(for: kind)
            )
        }.sorted { $0.totalSize > $1.totalSize }
    }

    /// Rebuilds the Free Space and Other Space rows from the current scanned total. Safe to
    /// call repeatedly as background sizes land.
    private func updateVolumeSpaceItems() {
        guard let root = rootNode, let url = scannedVolumeURL else { return }

        root.children.removeAll { [.otherSpace, .unscannedSpace, .systemVolumes, .freeSpace].contains($0.type) }
        defer { root.children.sort { $0.size > $1.size } }

        guard showFreeSpace || showOtherSpace else { return }

        do {
            // Only add volume space items when scanning a volume root
            let resourceValues = try url.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityKey,
                .isVolumeKey
            ])

            // Check if this is actually a volume root (like / or /Volumes/SomeDisk)
            let isVolumeRoot = resourceValues.isVolume ?? false
            let parentPath = url.deletingLastPathComponent().path
            let isVolumeMountPoint = parentPath == "/Volumes" || url.path == "/"

            guard isVolumeRoot || isVolumeMountPoint else {
                return // Not a volume root, don't add space items
            }

            guard let totalCapacity = resourceValues.volumeTotalCapacity,
                  let availableCapacity = resourceValues.volumeAvailableCapacity else {
                return
            }

            let scannedSize = root.size
            let totalSize = UInt64(totalCapacity)
            let freeSize = UInt64(availableCapacity)
            var otherSize = unscannedSize(total: totalSize, free: freeSize, scanned: scannedSize)

            if showOtherSpace && scanUsesAllocatedSize && url.path == "/",
               let mounts = try? UsageMountTable.current() {
                let volumeSize = min(otherSize, mounts.bytesOnUnscannedStartupVolumes())
                if volumeSize > 0 {
                    let volumesItem = FileNode(
                        url: url.appendingPathComponent("<macOS Volumes>"),
                        name: "macOS Swap, Boot, and Update Volumes",
                        size: volumeSize,
                        type: .systemVolumes
                    )
                    volumesItem.parent = root
                    root.children.append(volumesItem)
                    otherSize -= volumeSize
                }
            }

            if showOtherSpace && scanUsesAllocatedSize && otherSize > 0 {
                let scanIsIncomplete = root.isSizeIncomplete
                    || root.containsNode { $0.type == .incompleteSummary || $0.isScanExcluded }
                let otherItem = FileNode(
                    url: url.appendingPathComponent(scanIsIncomplete ? "<Not Scanned>" : "<Other Space>"),
                    name: scanIsIncomplete ? "Not Scanned (protected folders, cloud files, snapshots)" : "Other Space",
                    isDirectory: false,
                    isPackage: false,
                    size: otherSize,
                    type: scanIsIncomplete ? .unscannedSpace : .otherSpace
                )
                otherItem.parent = root
                root.children.append(otherItem)
            }

            if showFreeSpace && freeSize > 0 {
                let freeItem = FileNode(
                    url: url.appendingPathComponent("<Free Space>"),
                    name: "Free Space",
                    isDirectory: false,
                    isPackage: false,
                    size: freeSize,
                    type: .freeSpace
                )
                freeItem.parent = root
                root.children.append(freeItem)
            }

        } catch {
            // Ignore volume info errors
        }
    }
}

// MARK: - Supporting Types

enum TrashUsage: Equatable {
    case measuring
    case measured(UInt64)
    /// macOS did not allow the Trash to be read.
    case unavailable
}

struct ScanProgress {
    let filesScanned: Int
    let foldersScanned: Int
}
