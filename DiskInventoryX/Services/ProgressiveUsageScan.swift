//
//  ProgressiveUsageScan.swift
//  Disk Inventory X-Ray
//
//  Bounded, incremental scan scheduling and user-facing folder snapshots.
//

import Foundation

enum UsageCoverage: Sendable, Equatable {
    case measuring
    case complete
    case incomplete
    case excluded
}

struct UsageScanRow: Sendable {
    let entry: UsageEntry
    let bytes: UInt64
    let coverage: UsageCoverage
}

struct UsageFolderSnapshot: Sendable {
    let url: URL
    let folder: UsageScanRow
    let children: [UsageScanRow]
    let omittedCount: Int
    let omittedBytes: UInt64
    let isEnumerated: Bool
}

struct UsageScanUpdate: Sendable {
    let folders: [UsageFolderSnapshot]
    let filesVisited: Int
    let directoriesVisited: Int
    let isFinished: Bool
    let diagnostics: UsageScanDiagnostics?
}

struct UsageScanDiagnostics: Sendable {
    let elapsedSeconds: TimeInterval
    let timeToFirstRows: TimeInterval?
    let entriesVisited: Int
    let directoriesVisited: Int
    let metadataFailures: Int
    let skippedVolumeEntries: Int
    let skippedScopeEntries: Int
    let revisitedDirectories: Int
    let largestFolderBytes: UInt64
    let timeToFirstSizedChild: TimeInterval?
    let slowestChunkSeconds: TimeInterval

    var report: String {
        let firstRows = timeToFirstRows.map { String(format: "%.3f s", $0) } ?? "not shown"
        return """
        Disk Inventory X-Ray scan diagnostics
        Elapsed: \(String(format: "%.3f s", elapsedSeconds))
        Time to first rows: \(firstRows)
        Entries visited: \(entriesVisited)
        Directories visited: \(directoriesVisited)
        Metadata failures: \(metadataFailures)
        Entries outside selected volume: \(skippedVolumeEntries)
        Entries excluded by scan scope: \(skippedScopeEntries)
        Directories revisited: \(revisitedDirectories)
        Time to first sized child: \(timeToFirstSizedChild.map { String(format: "%.3f s", $0) } ?? "none")
        Slowest directory chunk: \(String(format: "%.3f s", slowestChunkSeconds))
        Largest measured folder: \(largestFolderBytes) bytes
        """
    }
}

/// Measures entries in bounded, resumable directory chunks. A completed child
/// contributes one row to its parent's ranking and can release its traversal state.
actor ProgressiveUsageScan {
    private static let entriesPerChunk = 128
    private static let visibleRowLimit = 500
    private static let cachedFolderLimit = 64
    private static let cursorLimit = 192

    private let rootURL: URL
    private let rootPath: String
    private let usePhysicalSize: Bool
    private let showPackageContents: Bool
    private let diagnosticsEnabled: Bool

    private var active: [String: Folder] = [:]
    private var work: [String] = []
    private var cached: [String: UsageFolderSnapshot] = [:]
    private var smallestCachedFolder: (path: String, bytes: UInt64)?
    private var completedRoot: UsageFolderSnapshot?
    private var watched: Set<String> = []
    private var dirty: Set<String> = []
    private var focusPath: String?
    private var pinnedPath: String?
    private var pinnedRows: [String: UsageScanRow] = [:]
    private var openCursors = 0
    private var running = false
    private var cancelled = false

    private var metrics = UsageWalkMetrics()
    private var startedAt: TimeInterval = 0
    private var firstRowsAt: TimeInterval?
    private var firstSizedChildAt: TimeInterval?
    private var slowestChunkSeconds: TimeInterval = 0
    private var lastPublishedAt: TimeInterval = 0
    private var lastYieldAt: TimeInterval = 0

    init(url: URL, usePhysicalSize: Bool, showPackageContents: Bool, diagnosticsEnabled: Bool) {
        rootURL = url.standardizedFileURL
        rootPath = rootURL.path
        self.usePhysicalSize = usePhysicalSize
        self.showPackageContents = showPackageContents
        self.diagnosticsEnabled = diagnosticsEnabled
    }

    @discardableResult
    func prioritize(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        guard running, !work.isEmpty, Self.isWithin(path, folder: rootPath) else { return false }
        pinnedPath = path
        pinnedRows.removeAll(keepingCapacity: true)
        var parentPath = url.deletingLastPathComponent().path
        var childPath = path
        while childPath != rootPath, Self.isWithin(parentPath, folder: rootPath) {
            if let parent = active[parentPath],
               let row = parent.ranking.row(at: childPath) {
                pinnedRows[childPath] = row
            }
            childPath = parentPath
            parentPath = URL(fileURLWithPath: childPath, isDirectory: true).deletingLastPathComponent().path
        }
        guard let entry = active[path]?.entry ?? cached[path]?.folder.entry,
              entry.canInspect else { return false }
        watched.insert(path)
        dirty.insert(path)
        focusPath = active[path] == nil ? nil : path
        // The next publication should show the requested rows without waiting for the
        // periodic progress tick.
        lastPublishedAt = 0
        return true
    }

    func cancel() {
        cancelled = true
    }

    func run(onUpdate: @escaping @MainActor @Sendable (UsageScanUpdate) -> Void) async throws {
        guard !running, completedRoot == nil else { throw UsageScanError.alreadyRunning }
        running = true
        cancelled = false
        startedAt = ProcessInfo.processInfo.systemUptime
        lastYieldAt = startedAt
        defer {
            for folder in active.values { closeCursor(folder) }
            active.removeAll()
            work.removeAll()
            running = false
        }

        let walker = try UsageWalker(
            root: rootURL, usePhysicalSize: usePhysicalSize,
            restrictToVolume: true, showPackageContents: showPackageContents
        )
        let root = Folder(entry: walker.root, parentPath: nil)
        active[rootPath] = root
        work.append(rootPath)

        while let path = takeWork() {
            try checkCancellation()
            guard let folder = active[path] else { continue }
            processChunk(folder, walker: walker)
            let now = ProcessInfo.processInfo.systemUptime
            let hasFirstRows = firstRowsAt == nil && path == rootPath
                && (folder.entryCount > 0 || folder.listingFinished)
            if hasFirstRows || now - lastPublishedAt >= 0.10 {
                await publish(onUpdate, at: now, finished: false)
            }
            // A completed empty directory is an inexpensive work item. Yielding after
            // each one would dominate scans containing thousands of them.
            if now - lastYieldAt >= 0.008 {
                lastYieldAt = now
                await Task.yield()
            }
        }

        try checkCancellation()
        dirty.insert(rootPath)
        await publish(onUpdate, at: ProcessInfo.processInfo.systemUptime, finished: true)
    }

    /// A measured breakdown can be opened without touching the filesystem again.
    /// The caller can scan just this subtree if the bounded cache has evicted it.
    func inspect(
        _ url: URL, onUpdate: @escaping @MainActor @Sendable (UsageScanUpdate) -> Void
    ) async throws {
        let path = url.standardizedFileURL.path
        guard let snapshot = path == rootPath ? completedRoot : cached[path],
              snapshot.folder.entry.canInspect else {
            throw UsageScanError.folderUnavailable(url)
        }
        let now = ProcessInfo.processInfo.systemUptime
        await onUpdate(makeUpdate(folders: [snapshot], at: now, finished: true))
    }

    private func processChunk(_ folder: Folder, walker: UsageWalker) {
        if folder.cursor == nil {
            do {
                guard openCursors < Self.cursorLimit else {
                    markListingFailure(folder)
                    return
                }
                folder.cursor = try walker.makeCursor(for: folder.entry)
                openCursors += 1
            } catch {
                markListingFailure(folder)
                return
            }
        }

        let start = diagnosticsEnabled ? ProcessInfo.processInfo.systemUptime : 0
        let chunk: UsageChunk
        do {
            chunk = try folder.cursor!.next(maximumEntries: Self.entriesPerChunk)
        } catch {
            markListingFailure(folder)
            return
        }
        if diagnosticsEnabled {
            slowestChunkSeconds = max(slowestChunkSeconds, ProcessInfo.processInfo.systemUptime - start)
        }
        metrics.add(chunk.metrics)
        folder.hasFailure = folder.hasFailure || chunk.metrics.failures > 0
        folder.hasExcludedContent = folder.hasExcludedContent
            || chunk.metrics.skippedScopeEntries > 0 || chunk.metrics.skippedVolumeEntries > 0

        var bytes: UInt64 = 0
        var children: [UsageEntry] = []
        let retainsRows = showPackageContents || !folder.entry.isPackage || folder.entry.path == rootPath
        for entry in chunk.entries {
            folder.entryCount += 1
            if entry.canMeasure {
                let child = Folder(entry: entry, parentPath: folder.entry.path)
                active[entry.path] = child
                folder.pendingChildren.insert(entry.path)
                children.append(entry)
            } else {
                bytes = Self.add(bytes, entry.bytes)
                if retainsRows {
                    folder.ranking.add(UsageScanRow(entry: entry, bytes: entry.bytes, coverage: .complete))
                }
            }
        }
        propagate(bytes, from: folder)
        if chunk.isFinished {
            folder.listingFinished = true
            closeCursor(folder)
        }
        let shouldKeepListing = !chunk.isFinished
        let listsVisibleNames = folder.entry.path == rootPath || watched.contains(folder.entry.path)
        // Enumerate a visible level before descending when its frontier is small.
        // A wide folder switches back to depth first to bound the queued siblings.
        let listFirst = listsVisibleNames && folder.pendingChildren.count < Self.visibleRowLimit
        if shouldKeepListing && !listFirst { work.append(folder.entry.path) }
        let scheduledChildren = folder.entry.path == rootPath
            ? children.sorted { Self.likelyUsefulness($0) < Self.likelyUsefulness($1) }
            : children
        work.append(contentsOf: scheduledChildren.map(\.path))
        if shouldKeepListing && listFirst { work.append(folder.entry.path) }
        finishReadyFolders(startingAt: folder)
    }

    private static func likelyUsefulness(_ entry: UsageEntry) -> Int {
        switch entry.name {
        case "Users", "Library", "dev", "Downloads", "Applications", ".cache", ".build":
            return 1
        default:
            return 0
        }
    }

    private func takeWork() -> String? {
        if openCursors == Self.cursorLimit,
           let path = work.last, active[path]?.cursor == nil,
           let index = work.lastIndex(where: {
               guard let folder = active[$0] else { return false }
               return folder.cursor != nil && folder.pendingChildren.count < Self.visibleRowLimit
           }) {
            return work.remove(at: index)
        }
        if let focusPath {
            if work.last.map({ Self.isWithin($0, folder: focusPath) }) != true,
               let index = work.lastIndex(where: { Self.isWithin($0, folder: focusPath) }) {
                return work.remove(at: index)
            }
        }
        return work.popLast()
    }

    private static func isWithin(_ path: String, folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    private func propagate(_ bytes: UInt64, from folder: Folder) {
        var current: Folder? = folder
        while let state = current {
            state.bytes = Self.add(state.bytes, bytes)
            markWatchedDirty(state.entry.path)
            current = state.parentPath.flatMap { active[$0] }
        }
    }

    private func markListingFailure(_ folder: Folder) {
        metrics.failures += 1
        folder.hasFailure = true
        folder.listingFinished = true
        closeCursor(folder)
        finishReadyFolders(startingAt: folder)
    }

    private func finishReadyFolders(startingAt folder: Folder) {
        var current: Folder? = folder
        while let state = current, state.listingFinished, state.pendingChildren.isEmpty {
            let path = state.entry.path
            if focusPath == path { focusPath = nil }
            let result = row(for: state)
            let parent = state.parentPath.flatMap { active[$0] }
            if let pinnedPath, Self.isWithin(pinnedPath, folder: path) {
                pinnedRows[path] = result
            }

            if path == rootPath {
                completedRoot = snapshot(for: state)
            } else if state.entry.canInspect {
                retainBreakdown(of: state)
            }

            if let parent {
                parent.pendingChildren.remove(path)
                if showPackageContents || !parent.entry.isPackage || parent.entry.path == rootPath {
                    parent.ranking.add(result)
                }
                parent.hasFailure = parent.hasFailure || result.coverage == .incomplete
                parent.hasExcludedContent = parent.hasExcludedContent || result.coverage == .excluded
                markWatchedDirty(parent.entry.path)
            }

            active.removeValue(forKey: path)
            markWatchedDirty(path)
            current = parent
        }
    }

    private func retainBreakdown(of folder: Folder) {
        let path = folder.entry.path
        if cached.count == Self.cachedFolderLimit {
            if smallestCachedFolder == nil {
                smallestCachedFolder = cached.min { $0.value.folder.bytes < $1.value.folder.bytes }
                    .map { (path: $0.key, bytes: $0.value.folder.bytes) }
            }
            guard let smallest = smallestCachedFolder,
                  folder.bytes > smallest.bytes || watched.contains(path) else { return }
            cached.removeValue(forKey: smallest.path)
            smallestCachedFolder = nil
        }
        cached[path] = snapshot(for: folder)
    }

    private func row(for folder: Folder) -> UsageScanRow {
        let coverage: UsageCoverage
        if !folder.listingFinished || !folder.pendingChildren.isEmpty {
            coverage = .measuring
        } else if folder.hasFailure {
            coverage = .incomplete
        } else if folder.hasExcludedContent {
            coverage = .excluded
        } else {
            coverage = .complete
        }
        return UsageScanRow(entry: folder.entry, bytes: folder.bytes, coverage: coverage)
    }

    private func snapshot(for folder: Folder) -> UsageFolderSnapshot {
        var ranking = folder.ranking
        var focusedChild: UsageScanRow?
        for childPath in folder.pendingChildren {
            guard let child = active[childPath] else { continue }
            let candidate = row(for: child)
            ranking.add(candidate)
            if let pinnedPath, Self.isWithin(pinnedPath, folder: childPath) { focusedChild = candidate }
        }
        if focusedChild == nil, let pinnedPath, Self.isWithin(pinnedPath, folder: folder.entry.path) {
            let prefix = folder.entry.path == "/" ? "/" : folder.entry.path + "/"
            if let name = pinnedPath.dropFirst(prefix.count).split(separator: "/").first {
                focusedChild = pinnedRows[prefix + name]
            }
        }
        var children = ranking.sortedRows
        if let focusedChild, !children.contains(where: { $0.entry.path == focusedChild.entry.path }) {
            if children.count == Self.visibleRowLimit { children.removeLast() }
            children.append(focusedChild)
            children.sort(by: TopRows.isBetter)
        }
        let shown = children.reduce(UInt64(0)) { Self.add($0, $1.bytes) }
        return UsageFolderSnapshot(
            url: folder.entry.url,
            folder: row(for: folder),
            children: children,
            omittedCount: max(0, folder.entryCount - children.count),
            omittedBytes: folder.bytes - min(shown, folder.bytes),
            isEnumerated: folder.listingFinished
        )
    }

    private func markWatchedDirty(_ path: String) {
        if path == rootPath || watched.contains(path) { dirty.insert(path) }
    }

    private func publish(
        _ onUpdate: @escaping @MainActor @Sendable (UsageScanUpdate) -> Void,
        at now: TimeInterval, finished: Bool
    ) async {
        lastPublishedAt = now
        let updates = dirty.compactMap { path -> UsageFolderSnapshot? in
            if let folder = active[path] { return snapshot(for: folder) }
            return path == rootPath ? completedRoot : cached[path]
        }
        dirty.removeAll(keepingCapacity: true)
        if let root = updates.first(where: { $0.folder.entry.path == rootPath }) {
            if firstRowsAt == nil && (!root.children.isEmpty || root.isEnumerated) { firstRowsAt = now }
            if firstSizedChildAt == nil && root.children.contains(where: {
                $0.bytes > 0 && $0.coverage == .complete
            }) { firstSizedChildAt = now }
        }
        await onUpdate(makeUpdate(folders: updates, at: now, finished: finished))
    }

    private func makeUpdate(folders: [UsageFolderSnapshot], at now: TimeInterval, finished: Bool) -> UsageScanUpdate {
        let diagnostics = diagnosticsEnabled ? UsageScanDiagnostics(
            elapsedSeconds: max(0, now - startedAt),
            timeToFirstRows: firstRowsAt.map { max(0, $0 - startedAt) },
            entriesVisited: metrics.entries,
            directoriesVisited: metrics.directories,
            metadataFailures: metrics.failures,
            skippedVolumeEntries: metrics.skippedVolumeEntries,
            skippedScopeEntries: metrics.skippedScopeEntries,
            revisitedDirectories: 0,
            largestFolderBytes: completedRoot?.folder.bytes ?? active[rootPath]?.bytes ?? 0,
            timeToFirstSizedChild: firstSizedChildAt.map { max(0, $0 - startedAt) },
            slowestChunkSeconds: slowestChunkSeconds
        ) : nil
        return UsageScanUpdate(
            folders: folders, filesVisited: metrics.files,
            directoriesVisited: metrics.directories, isFinished: finished, diagnostics: diagnostics
        )
    }

    private func checkCancellation() throws {
        if cancelled || Task.isCancelled { throw CancellationError() }
    }

    private func closeCursor(_ folder: Folder) {
        guard let cursor = folder.cursor else { return }
        cursor.close()
        folder.cursor = nil
        openCursors -= 1
    }

    private static func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }

    private final class Folder {
        let entry: UsageEntry
        let parentPath: String?
        var cursor: UsageDirectoryCursor?
        var pendingChildren: Set<String> = []
        var ranking = TopRows()
        var bytes: UInt64 = 0
        var entryCount = 0
        var listingFinished = false
        var hasFailure = false
        var hasExcludedContent = false

        init(entry: UsageEntry, parentPath: String?) {
            self.entry = entry
            self.parentPath = parentPath
        }
    }

    /// The least useful retained item is at the root of the heap. New items outside
    /// the largest 500 are discarded without losing their contribution to total bytes.
    private struct TopRows {
        private var heap: [UsageScanRow] = []

        var sortedRows: [UsageScanRow] { heap.sorted(by: Self.isBetter) }

        func row(at path: String) -> UsageScanRow? { heap.first { $0.entry.path == path } }

        mutating func add(_ row: UsageScanRow) {
            if heap.count < ProgressiveUsageScan.visibleRowLimit {
                heap.append(row)
                var index = heap.count - 1
                while index > 0 {
                    let parent = (index - 1) / 2
                    guard Self.isBetter(heap[parent], heap[index]) else { break }
                    heap.swapAt(index, parent)
                    index = parent
                }
            } else if Self.isBetter(row, heap[0]) {
                heap[0] = row
                var index = 0
                while index * 2 + 1 < heap.count {
                    let left = index * 2 + 1
                    let right = left + 1
                    let worse = right < heap.count && Self.isBetter(heap[left], heap[right]) ? right : left
                    guard Self.isBetter(heap[index], heap[worse]) else { break }
                    heap.swapAt(index, worse)
                    index = worse
                }
            }
        }

        static func isBetter(_ first: UsageScanRow, _ second: UsageScanRow) -> Bool {
            if first.bytes != second.bytes { return first.bytes > second.bytes }
            return first.entry.name < second.entry.name
        }
    }
}

enum UsageScanError: LocalizedError {
    case alreadyRunning
    case folderUnavailable(URL)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "This scan is already running or has finished."
        case .folderUnavailable(let url): return "Reload the contents of \(url.lastPathComponent)."
        }
    }
}
