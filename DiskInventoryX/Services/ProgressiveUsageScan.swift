//
//  ProgressiveUsageScan.swift
//  Disk Inventory X-Ray
//
//  Bounded, incremental scan scheduling and user-facing folder snapshots.
//

import Darwin
import Foundation

enum UsageCoverage: Sendable, Equatable {
    case measuring
    case complete
    /// Some contents beneath this folder could not be read, so its size is a lower bound.
    case incomplete
    /// The folder itself could not be listed.
    case unreadable
    case excluded

    var isMissingContents: Bool { self == .incomplete || self == .unreadable }
}

struct UsageScanRow: Sendable {
    let entry: UsageEntry
    let bytes: UInt64
    let coverage: UsageCoverage

    func subtracting(_ amount: UInt64) -> UsageScanRow {
        UsageScanRow(entry: entry, bytes: bytes - min(bytes, amount), coverage: coverage)
    }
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
    let unreadableItems: Int
    let isFinished: Bool
    let diagnostics: UsageScanDiagnostics?
}

struct UsageScanDiagnostics: Sendable {
    let workerLimit: Int
    let peakBatchSize: Int
    let elapsedSeconds: TimeInterval
    let timeToFirstRows: TimeInterval?
    let entriesVisited: Int
    let directoriesVisited: Int
    let metadataFailures: Int
    let skippedVolumeEntries: Int
    let skippedScopeEntries: Int
    let skippedCloudDirectories: Int
    let revisitedDirectories: Int
    let largestFolderBytes: UInt64
    let timeToFirstSizedChild: TimeInterval?
    let slowestChunkSeconds: TimeInterval

    var report: String {
        let firstRows = timeToFirstRows.map { String(format: "%.3f s", $0) } ?? "not shown"
        return """
        Disk Inventory X-Ray scan diagnostics
        Elapsed: \(String(format: "%.3f s", elapsedSeconds))
        Directory worker limit: \(workerLimit)
        Largest directory batch: \(peakBatchSize)
        Time to first rows: \(firstRows)
        Entries visited: \(entriesVisited)
        Directories visited: \(directoriesVisited)
        Metadata failures: \(metadataFailures)
        Entries outside selected volume: \(skippedVolumeEntries)
        Entries excluded by scan scope: \(skippedScopeEntries)
        Cloud locations left offline: \(skippedCloudDirectories)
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
    /// Breakdowns of the largest folders stay available after the scan, so opening
    /// one of them does not walk the filesystem again.
    static let cachedFolderLimit = 2_048
    private static let cursorLimit = 192

    private let rootURL: URL
    private let rootPath: String
    private let usePhysicalSize: Bool
    private let showPackageContents: Bool
    private let diagnosticsEnabled: Bool
    private let workerLimit: Int

    private var active: [String: Folder] = [:]
    private var work: [String] = []
    private var cached: [String: UsageFolderSnapshot] = [:]
    private var smallestCachedFolder: (path: String, bytes: UInt64)?
    private var completedRoot: UsageFolderSnapshot?
    private var watched: Set<String> = []
    private var publishedWatchedRows: Set<String> = []
    private var dirty: Set<String> = []
    private var focusPath: String?
    private var pinnedPath: String?
    private var pinnedRows: [String: UsageScanRow] = [:]
    private var openCursors = 0
    private var running = false
    private var cancelled = false
    private var excludedPaths: Set<String> = []

    private var metrics = UsageWalkMetrics()
    private var startedAt: TimeInterval = 0
    private var firstRowsAt: TimeInterval?
    private var firstSizedChildAt: TimeInterval?
    private var slowestChunkSeconds: TimeInterval = 0
    private var peakBatchSize = 0
    private var lastPublishedAt: TimeInterval = 0
    private var lastYieldAt: TimeInterval = 0

    init(
        url: URL, usePhysicalSize: Bool, showPackageContents: Bool, diagnosticsEnabled: Bool,
        workerLimit: Int? = nil
    ) {
        rootURL = url.standardizedFileURL
        rootPath = rootURL.path
        self.usePhysicalSize = usePhysicalSize
        self.showPackageContents = showPackageContents
        self.diagnosticsEnabled = diagnosticsEnabled
        let machine = ProcessInfo.processInfo
        self.workerLimit = min(4, max(1, workerLimit ?? Self.recommendedWorkerLimit(
            activeProcessorCount: machine.activeProcessorCount, physicalMemory: machine.physicalMemory
        )))
    }

    nonisolated static func recommendedWorkerLimit(activeProcessorCount: Int, physicalMemory: UInt64) -> Int {
        if activeProcessorCount <= 2 { return 1 }
        if activeProcessorCount <= 6 || physicalMemory <= 8 * 1_024 * 1_024 * 1_024 { return 2 }
        return 4
    }

    @discardableResult
    func prioritize(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        // Work can be active even when all queued directories are in the current batch.
        guard running, !active.isEmpty, Self.isWithin(path, folder: rootPath) else { return false }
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

    /// Removes successfully trashed subtrees from this scan. Fallback rows cover
    /// folders whose traversal state was already evicted when trash completed.
    func excludeTrashedSubtrees(_ rows: [UsageScanRow]) {
        let ordered = rows.sorted { $0.entry.path.count < $1.entry.path.count }
        var excludedRoots: [String] = []
        for row in ordered where !excludedRoots.contains(where: { Self.isWithin(row.entry.path, folder: $0) }) {
            let path = row.entry.path
            excludedRoots.append(path)
            // A focused inspection may itself be inside the moved subtree.
            if Self.isWithin(rootPath, folder: path) {
                cancelled = true
                cached.removeAll()
                completedRoot = nil
                return
            }
            guard Self.isWithin(path, folder: rootPath), excludedPaths.insert(path).inserted else { continue }
            let parentPath = row.entry.url.deletingLastPathComponent().path
            let parent = active[parentPath]
            let rankedBytes = parent?.ranking.remove(path: path)
            let accounted = active[path]?.bytes ?? rankedBytes ?? cached[path]?.folder.bytes ?? row.bytes
            if let parent {
                parent.pendingChildren.remove(path)
                parent.entryCount = max(0, parent.entryCount - 1)
            }

            // A finished child lives in its parent's ranking, an unfinished one
            // contributes through its active state. Walk through cache gaps too.
            var child = path
            while child != rootPath {
                let ancestor = (child as NSString).deletingLastPathComponent
                if let folder = active[ancestor] {
                    folder.bytes = Self.subtract(folder.bytes, accounted)
                    if child != path { folder.ranking.subtract(bytes: accounted, at: child) }
                }
                if let snapshot = cached[ancestor] {
                    cached[ancestor] = Self.removing(path: path, from: snapshot, bytes: accounted)
                }
                if let pinned = pinnedRows[ancestor] {
                    pinnedRows[ancestor] = pinned.subtracting(accounted)
                }
                markWatchedDirty(ancestor)
                child = ancestor
            }
            if let completedRoot {
                self.completedRoot = Self.removing(path: path, from: completedRoot, bytes: accounted)
            }
            smallestCachedFolder = nil
            if row.entry.isDirectory {
                func removed(_ candidate: String) -> Bool { Self.isWithin(candidate, folder: path) }
                for descendant in active.keys.filter(removed) {
                    if let folder = active.removeValue(forKey: descendant) { closeCursor(folder) }
                }
                work.removeAll(where: removed)
                for key in cached.keys.filter(removed) { cached.removeValue(forKey: key) }
                watched = watched.filter { !removed($0) }
                if let pinnedPath, removed(pinnedPath) {
                    self.pinnedPath = nil
                    focusPath = nil
                    pinnedRows.removeAll()
                }
            }
            if let parent { finishReadyFolders(startingAt: parent) }
        }
    }

    /// Returns a fresh root and watched-folder publication after callers suspend
    /// ordinary scan callbacks during a tree mutation such as moving items to Trash.
    func currentUpdate(finished: Bool) -> UsageScanUpdate {
        var paths = watched
        paths.insert(rootPath)
        let snapshots = paths.compactMap { path in
            active[path].map(snapshot(for:)) ?? (path == rootPath ? completedRoot : cached[path])
        }
        dirty.subtract(paths)
        return makeUpdate(folders: snapshots, at: ProcessInfo.processInfo.systemUptime, finished: finished)
    }

    func run(onUpdate: @escaping @MainActor @Sendable (UsageScanUpdate) async -> Void) async throws {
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

        while !work.isEmpty {
            try checkCancellation()
            let folders = takeBatch()
            let requests = folders.map { ChunkRequest(entry: $0.entry, cursor: $0.cursor) }
            let reads = await readBatch(requests, walker: walker)
            try checkCancellation()
            peakBatchSize = max(peakBatchSize, requests.count)
            var hasFirstRows = false
            for (folder, read) in zip(folders, reads) {
                guard active[folder.entry.path] === folder else { continue }
                switch read {
                case .success(let read):
                    if folder.cursor == nil {
                        folder.cursor = read.cursor
                        openCursors += 1
                    }
                    slowestChunkSeconds = max(slowestChunkSeconds, read.elapsed)
                    applyChunk(read.chunk, to: folder)
                case .cloudExcluded:
                    markListingUnavailable(folder, cloudExcluded: true)
                case .failure:
                    markListingUnavailable(folder)
                }
                hasFirstRows = hasFirstRows || needsFirstRows(for: folder)
            }
            let now = ProcessInfo.processInfo.systemUptime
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

    private struct ChunkRequest: Sendable {
        let entry: UsageEntry
        let cursor: UsageDirectoryCursor?
    }

    private struct ChunkRead: Sendable {
        let cursor: UsageDirectoryCursor
        let chunk: UsageChunk
        let elapsed: TimeInterval
    }

    private enum ChunkReadResult: Sendable {
        case success(ChunkRead)
        case cloudExcluded
        case failure
    }

    private func readBatch(_ requests: [ChunkRequest], walker: UsageWalker) async -> [ChunkReadResult] {
        guard let first = requests.first else { return [] }
        let timed = diagnosticsEnabled
        if requests.count == 1 {
            return [Self.readChunk(first, walker: walker, timed: timed)]
        }

        // Each task owns one cursor for this batch. Only the scanner actor can
        // schedule more reads or change totals, coverage, and row rankings.
        return await withTaskGroup(of: (Int, ChunkReadResult).self) { group in
            for (index, request) in requests.enumerated() {
                group.addTask {
                    (index, Self.readChunk(request, walker: walker, timed: timed))
                }
            }
            var reads = [ChunkReadResult](repeating: .failure, count: requests.count)
            for await (index, read) in group { reads[index] = read }
            return reads
        }
    }

    private nonisolated static func readChunk(
        _ request: ChunkRequest, walker: UsageWalker, timed: Bool
    ) -> ChunkReadResult {
        guard !Task.isCancelled else { return .failure }
        do {
            let read = try walker.readDirectoryChunk(
                for: request.entry, continuing: request.cursor, maximumEntries: entriesPerChunk, timed: timed
            )
            return .success(ChunkRead(cursor: read.cursor, chunk: read.chunk, elapsed: read.elapsed))
        } catch UsageWalkerError.cloudFolder {
            return .cloudExcluded
        } catch UsageWalkerError.cannotOpen(_, let code) where code == EDEADLK {
            return .cloudExcluded
        } catch {
            return .failure
        }
    }

    private func applyChunk(_ chunk: UsageChunk, to folder: Folder) {
        metrics.add(chunk.metrics)
        folder.hasFailure = folder.hasFailure || chunk.metrics.failures > 0
        folder.hasExcludedContent = folder.hasExcludedContent
            || chunk.metrics.skippedScopeEntries > 0 || chunk.metrics.skippedVolumeEntries > 0
            || chunk.metrics.skippedCloudDirectories > 0

        var bytes = chunk.hiddenFileBytes
        var children: [UsageEntry] = []
        for entry in chunk.entries where !excludedPaths.contains(entry.path) {
            folder.entryCount += 1
            if entry.canMeasure {
                let child = Folder(entry: entry, parentPath: folder.entry.path)
                active[entry.path] = child
                folder.pendingChildren.insert(entry.path)
                children.append(entry)
            } else {
                bytes = Self.add(bytes, entry.bytes)
                let coverage: UsageCoverage = entry.isDirectory && entry.isDataless ? .excluded : .complete
                folder.ranking.add(UsageScanRow(entry: entry, bytes: entry.bytes, coverage: coverage))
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

    private func takeBatch() -> [Folder] {
        var folders: [Folder] = []
        var reservedCursors = 0
        while folders.count < workerLimit {
            let hasCursorRoom = openCursors + reservedCursors < Self.cursorLimit
            guard let path = takeWork(hasCursorRoom: hasCursorRoom) else { break }
            guard let folder = active[path] else { continue }
            if folder.cursor == nil && !hasCursorRoom {
                // An in-flight cursor may close after this batch. Only report a
                // limit failure when the batch cannot make room for more work.
                if folders.isEmpty {
                    markListingUnavailable(folder)
                } else {
                    work.append(path)
                }
                break
            }
            let listsFirst = path == rootPath || (path == focusPath && !publishedWatchedRows.contains(path))
            if listsFirst && !folders.isEmpty {
                work.append(path)
                break
            }
            if folder.cursor == nil { reservedCursors += 1 }
            folders.append(folder)
            if listsFirst { break }
        }
        return folders
    }

    private func takeWork(hasCursorRoom: Bool) -> String? {
        if !hasCursorRoom,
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

    private func markListingUnavailable(_ folder: Folder, cloudExcluded: Bool = false) {
        if cloudExcluded {
            metrics.skippedCloudDirectories += 1
            folder.hasExcludedContent = true
        } else {
            metrics.failures += 1
            folder.hasFailure = true
            folder.isUnreadable = folder.entryCount == 0
        }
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
                if parent.entry.canInspect || parent.entry.path == rootPath {
                    parent.ranking.add(result)
                }
                parent.hasFailure = parent.hasFailure || result.coverage.isMissingContents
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
        } else if folder.isUnreadable {
            coverage = .unreadable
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

    private func needsFirstRows(for folder: Folder) -> Bool {
        guard folder.entryCount > 0 || folder.listingFinished else { return false }
        let path = folder.entry.path
        if path == rootPath { return firstRowsAt == nil }
        return watched.contains(path) && !publishedWatchedRows.contains(path)
    }

    private func publish(
        _ onUpdate: @escaping @MainActor @Sendable (UsageScanUpdate) async -> Void,
        at now: TimeInterval, finished: Bool
    ) async {
        lastPublishedAt = now
        let updates = dirty.compactMap { path -> UsageFolderSnapshot? in
            if let folder = active[path] { return snapshot(for: folder) }
            return path == rootPath ? completedRoot : cached[path]
        }
        dirty.removeAll(keepingCapacity: true)
        for folder in updates where !folder.children.isEmpty || folder.isEnumerated {
            let path = folder.folder.entry.path
            if watched.contains(path) { publishedWatchedRows.insert(path) }
        }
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
            workerLimit: workerLimit,
            peakBatchSize: peakBatchSize,
            elapsedSeconds: max(0, now - startedAt),
            timeToFirstRows: firstRowsAt.map { max(0, $0 - startedAt) },
            entriesVisited: metrics.entries,
            directoriesVisited: metrics.directories,
            metadataFailures: metrics.failures,
            skippedVolumeEntries: metrics.skippedVolumeEntries,
            skippedScopeEntries: metrics.skippedScopeEntries,
            skippedCloudDirectories: metrics.skippedCloudDirectories,
            revisitedDirectories: 0,
            largestFolderBytes: completedRoot?.folder.bytes ?? active[rootPath]?.bytes ?? 0,
            timeToFirstSizedChild: firstSizedChildAt.map { max(0, $0 - startedAt) },
            slowestChunkSeconds: slowestChunkSeconds
        ) : nil
        return UsageScanUpdate(
            folders: folders, filesVisited: metrics.files,
            directoriesVisited: metrics.directories, unreadableItems: metrics.failures,
            isFinished: finished, diagnostics: diagnostics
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

    private static func subtract(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 { lhs >= rhs ? lhs - rhs : 0 }

    private static func removing(path: String, from snapshot: UsageFolderSnapshot, bytes: UInt64) -> UsageFolderSnapshot {
        let folderPath = snapshot.url.standardizedFileURL.path
        guard isWithin(path, folder: folderPath) else { return snapshot }
        var foundVisibleAncestor = false
        let children = snapshot.children.compactMap { child -> UsageScanRow? in
            guard isWithin(path, folder: child.entry.path) else { return child }
            foundVisibleAncestor = true
            return child.entry.path == path ? nil : child.subtracting(bytes)
        }
        let isDirectChild = URL(fileURLWithPath: path).deletingLastPathComponent().path == folderPath
        return UsageFolderSnapshot(
            url: snapshot.url,
            folder: snapshot.folder.subtracting(bytes),
            children: children.sorted(by: TopRows.isBetter),
            omittedCount: max(0, snapshot.omittedCount - (isDirectChild && !foundVisibleAncestor ? 1 : 0)),
            omittedBytes: subtract(snapshot.omittedBytes, foundVisibleAncestor ? 0 : bytes),
            isEnumerated: snapshot.isEnumerated
        )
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
        var isUnreadable = false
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

        mutating func remove(path: String) -> UInt64? {
            guard let row = heap.first(where: { $0.entry.path == path }) else { return nil }
            let retained = heap.filter { $0.entry.path != path }
            heap.removeAll(keepingCapacity: true)
            for item in retained { add(item) }
            return row.bytes
        }

        mutating func subtract(bytes: UInt64, at path: String) {
            guard let row = row(at: path) else { return }
            _ = remove(path: path)
            add(row.subtracting(bytes))
        }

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
