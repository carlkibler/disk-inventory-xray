//
//  PerformanceTests.swift
//  DiskInventoryXTests
//

import Combine
import Darwin
import XCTest
@testable import DiskInventoryX

@MainActor
final class ProgressiveUsageContractTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProgressiveUsageContractTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testTrashDuringScanDoesNotRestoreQueuedResults() async throws {
        let root = temporaryDirectory.appendingPathComponent("scan", isDirectory: true)
        let destination = temporaryDirectory.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 80_000).write(to: root.appendingPathComponent("remove"))
        try Data(repeating: 2, count: 16_000).write(to: root.appendingPathComponent("keep"))
        let state = AppState { try FileManager.default.moveItem(at: $0, to: destination) }
        var requested = false
        let observation = state.$treeGeneration.sink { _ in
            guard !requested, state.isScanning,
                  let target = state.rootNode?.children.first(where: { $0.name == "remove" }) else { return }
            requested = true
            state.moveToTrash(target)
        }
        await state.scan(url: root)
        observation.cancel()
        XCTAssertTrue(requested)
        XCTAssertNil(state.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        let result = try XCTUnwrap(state.rootNode)
        XCTAssertEqual(result.children.map(\.name), ["keep"])
        XCTAssertEqual(result.size, result.children.first?.size)
        XCTAssertEqual(state.kindStatistics.reduce(0) { $0 + $1.totalSize }, result.size)
    }

    func testHiddenFilesAreIncludedInRowsAndSizes() async throws {
        let hiddenFile = temporaryDirectory.appendingPathComponent(".hidden-data")
        try Data(repeating: 1, count: 23).write(to: hiddenFile)
        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var snapshots: [String: UsageFolderSnapshot] = [:]
        var finished = false
        try await scanner.run { update in
            update.folders.forEach { snapshots[$0.url.path] = $0 }
            finished = update.isFinished
        }

        XCTAssertTrue(finished)
        let root = try XCTUnwrap(snapshots[temporaryDirectory.path])
        XCTAssertEqual(root.folder.bytes, 23)
        XCTAssertEqual(root.children.first?.entry.name, ".hidden-data")
        XCTAssertEqual(root.children.first?.bytes, 23)
    }

    func testPackageContentsAreCountedWhenHiddenAndVisibleWhenEnabled() async throws {
        let package = temporaryDirectory.appendingPathComponent("Example.app", isDirectory: true)
        let contents = package.appendingPathComponent("Contents/Resources/Deep", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 37).write(to: contents.appendingPathComponent("payload"))
        try Data(repeating: 3, count: 11).write(to: package.appendingPathComponent("loose-file"))

        let hiddenScanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var hiddenSnapshots: [String: UsageFolderSnapshot] = [:]
        var hiddenFinished = false
        try await hiddenScanner.run { update in
            update.folders.forEach { hiddenSnapshots[$0.url.path] = $0 }
            hiddenFinished = update.isFinished
        }
        XCTAssertTrue(hiddenFinished)
        let hiddenRoot = try XCTUnwrap(hiddenSnapshots[temporaryDirectory.path])
        let hiddenPackage = try XCTUnwrap(hiddenRoot.children.first { $0.entry.url.path == package.path })
        XCTAssertTrue(hiddenPackage.entry.isPackage)
        XCTAssertEqual(hiddenPackage.bytes, 48)
        XCTAssertFalse(hiddenPackage.entry.canInspect)
        do {
            try await hiddenScanner.inspect(contents) { _ in }
            XCTFail("A hidden bundle directory should not have a cached breakdown")
        } catch UsageScanError.folderUnavailable {
        }

        let visibleScanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: true,
            diagnosticsEnabled: false
        )
        var visibleSnapshots: [String: UsageFolderSnapshot] = [:]
        var visibleFinished = false
        try await visibleScanner.run { update in
            update.folders.forEach { visibleSnapshots[$0.url.path] = $0 }
            visibleFinished = update.isFinished
        }
        XCTAssertTrue(visibleFinished)
        let visibleRoot = try XCTUnwrap(visibleSnapshots[temporaryDirectory.path])
        let visiblePackage = try XCTUnwrap(visibleRoot.children.first { $0.entry.url.path == package.path })
        XCTAssertEqual(visiblePackage.bytes, 48)
        XCTAssertTrue(visiblePackage.entry.canInspect)
        XCTAssertEqual(hiddenPackage.bytes, visiblePackage.bytes)

        var inspectedSnapshots: [String: UsageFolderSnapshot] = [:]
        var inspectionFinished = false
        try await visibleScanner.inspect(package) { update in
            update.folders.forEach { inspectedSnapshots[$0.url.path] = $0 }
            inspectionFinished = update.isFinished
        }
        XCTAssertTrue(inspectionFinished)
        let packageContents = try XCTUnwrap(inspectedSnapshots[package.path])
        XCTAssertEqual(packageContents.children.map(\.entry.name).sorted(), ["Contents", "loose-file"])
        XCTAssertEqual(packageContents.children.reduce(UInt64.zero) { $0 + $1.bytes }, visiblePackage.bytes)
        try await visibleScanner.inspect(contents) { update in
            XCTAssertEqual(update.folders.first?.children.first?.entry.name, "payload")
        }

        let packageRootScanner = ProgressiveUsageScan(
            url: package,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var packageRoot: UsageFolderSnapshot?
        try await packageRootScanner.run { update in
            packageRoot = update.folders.first { $0.url.path == package.path }
        }
        XCTAssertEqual(packageRoot?.folder.bytes, visiblePackage.bytes)
        XCTAssertEqual(packageRoot?.children.map(\.entry.name).sorted(), ["Contents", "loose-file"])
    }

    /// Opt-in timing of a real folder: `TEST_RUNNER_DIX_BENCH_PATH=~/dev ./run-tests.sh
    /// -only-testing:DiskInventoryXTests/ProgressiveUsageContractTests/testBenchmarkScanOfChosenFolder`,
    /// then read `$TMPDIR/dix-bench.log`.
    func testBenchmarkScanOfChosenFolder() async throws {
        guard let path = ProcessInfo.processInfo.environment["DIX_BENCH_PATH"] else {
            throw XCTSkip("Set DIX_BENCH_PATH to time a scan.")
        }
        func recycledVnodes() -> Int {
            var value = 0
            var size = MemoryLayout<Int>.size
            sysctlbyname("kern.num_recycledvnodes", &value, &size, nil, 0)
            return value
        }
        let scanner = ProgressiveUsageScan(
            url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true),
            usePhysicalSize: true, showPackageContents: false, diagnosticsEnabled: false
        )
        let recycledBefore = recycledVnodes()
        let start = ProcessInfo.processInfo.systemUptime
        var last: UsageScanUpdate?
        try await scanner.run { last = $0 }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let update = try XCTUnwrap(last)
        let bytes = update.folders.map(\.folder.bytes).max() ?? 0
        let result = "files=\(update.filesVisited) folders=\(update.directoriesVisited) bytes=\(bytes) "
            + "seconds=\(String(format: "%.2f", elapsed)) vnodesRecycled=\(recycledVnodes() - recycledBefore)\n"
        // xcodebuild hides test output, so the result goes where the caller can read it.
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("dix-bench.log")
        let existing = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        try (existing + result).write(to: log, atomically: true, encoding: .utf8)
    }

    func testProgressEntryCountsNeverDecrease() async throws {
        for index in 0..<300 {
            try Data(repeating: 0, count: 16)
                .write(to: temporaryDirectory.appendingPathComponent("file-\(index)"))
        }
        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var observations: [(Int, Int)] = []
        try await scanner.run { update in
            observations.append((update.filesVisited, update.directoriesVisited))
        }

        XCTAssertGreaterThan(observations.count, 1)
        for (previous, current) in zip(observations, observations.dropFirst()) {
            XCTAssertGreaterThanOrEqual(current.0, previous.0)
            XCTAssertGreaterThanOrEqual(current.1, previous.1)
        }
        XCTAssertEqual(observations.last?.0, 300)
    }

    func testMainDiskRootListingOmitsNetworkVolumeAndLookupNamespaces() throws {
        let walker = try UsageWalker(
            root: URL(fileURLWithPath: "/", isDirectory: true),
            usePhysicalSize: false,
            restrictToVolume: true
        )
        let (cursor, chunk, _) = try walker.readDirectoryChunk(for: walker.root, maximumEntries: 1_024)
        defer { cursor.close() }
        let excludedNames: Set<String> = [
            "Network", "Volumes", ".file", ".nofollow", ".resolve", ".vol"
        ]
        XCTAssertTrue(Set(chunk.entries.map(\.name)).isDisjoint(with: excludedNames))
        XCTAssertGreaterThan(chunk.metrics.skippedScopeEntries, 0)

        // /Users is a firmlink into the Data volume; the scan must be able to enter it.
        let users = try XCTUnwrap(chunk.entries.first { $0.name == "Users" })
        let (usersCursor, _, _) = try walker.readDirectoryChunk(for: users, maximumEntries: 16)
        usersCursor.close()
    }

    func testVolumePolicyUsesDeepestMountAndSkipsNestedMountsByName() {
        let mounts = UsageMountTable(mounts: [
            .init(path: "/", type: "apfs", isLocal: true),
            .init(path: "/Volumes/Work", type: "exfat", isLocal: true),
            .init(path: "/Volumes/Work/Share", type: "smbfs", isLocal: false),
            .init(path: "/Volumes/Work/Cloud", type: "macfuse", isLocal: true),
            .init(path: "/Volumes/Work/Local", type: "apfs", isLocal: true)
        ])
        XCTAssertTrue(mounts.allowsScan(at: "/Volumes/Work/Folder"))
        XCTAssertTrue(mounts.allowsScan(at: "/Volumes/Work/Share-old"))
        XCTAssertFalse(mounts.allowsScan(at: "/Volumes/Work/Share/Folder"))
        XCTAssertFalse(mounts.allowsScan(at: "/Volumes/Work/Cloud"))
        XCTAssertEqual(mounts.childrenToSkip(under: "/Volumes/Work", restrictToVolume: true),
                       ["/Volumes/Work": ["Share", "Cloud", "Local"]])
        XCTAssertEqual(mounts.childrenToSkip(under: "/Volumes/Work", restrictToVolume: false),
                       ["/Volumes/Work": ["Share", "Cloud"]])
    }

    func testVolumePolicyChecksIntermediateSymlinkBeforeOpeningItsTarget() throws {
        let path = try XCTUnwrap(realpath(temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let remote = root.appendingPathComponent("network-share", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        // The target does not exist. A premature lookup would report ENOENT
        // instead of rejecting the simulated mount before touching it.
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: remote)
        let mounts = UsageMountTable(mounts: [
            .init(path: "/", type: "apfs", isLocal: true),
            .init(path: remote.path, type: "smbfs", isLocal: false)
        ])
        XCTAssertThrowsError(try mounts.checkedRootPath(alias.appendingPathComponent("folder"))) { error in
            guard case UsageWalkerError.unsupportedVolume(let rejected) = error else {
                return XCTFail("Expected the mount to be rejected, got \(error)")
            }
            XCTAssertEqual(rejected.path, remote.path)
        }
    }

    func testCloudPolicyIsActiveDuringReadsAndRestoredAfterAnError() throws {
        struct TestError: Error {}
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let before = getiopolicy_np(type, scope)
        XCTAssertGreaterThanOrEqual(before, 0)
        XCTAssertThrowsError(try UsageWalker.withoutDownloading {
            XCTAssertEqual(getiopolicy_np(type, scope), IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            throw TestError()
        }) { XCTAssertTrue($0 is TestError) }
        XCTAssertEqual(getiopolicy_np(type, scope), before)
    }

    func testSparseDiskImageUsesAllocatedBlocksInPhysicalMode() throws {
        let image = temporaryDirectory.appendingPathComponent("disk.img")
        try Data([1]).write(to: image)
        let file = try FileHandle(forWritingTo: image)
        let logical: UInt64 = 64 << 20
        try file.truncate(atOffset: logical)
        try file.synchronize()
        try file.close()

        func size(usePhysicalSize: Bool) throws -> UInt64 {
            let walker = try UsageWalker(
                root: temporaryDirectory, usePhysicalSize: usePhysicalSize, restrictToVolume: true
            )
            let (cursor, chunk, _) = try walker.readDirectoryChunk(for: walker.root, maximumEntries: 128)
            defer { cursor.close() }
            return try XCTUnwrap(chunk.entries.first { $0.name == "disk.img" }).bytes
        }
        XCTAssertEqual(try size(usePhysicalSize: false), logical)
        let allocated = try size(usePhysicalSize: true)
        XCTAssertGreaterThan(allocated, 0)
        XCTAssertLessThan(allocated, logical)
    }
}

final class TreeMapLayoutTests: XCTestCase {
    func testLayoutIsRepeatableAndFitsCanvas() {
        let root = FileNode(url: URL(fileURLWithPath: "/tmp/root"), name: "root", isDirectory: true, size: 100)
        let large = FileNode(url: URL(fileURLWithPath: "/tmp/large"), name: "large", size: 60)
        let folder = FileNode(url: URL(fileURLWithPath: "/tmp/folder"), name: "folder", isDirectory: true, size: 40)
        let nested = FileNode(url: URL(fileURLWithPath: "/tmp/nested"), name: "nested", size: 40)
        folder.children = [nested]
        folder.children.forEach { $0.parent = folder }
        root.children = [folder, large]
        root.children.forEach { $0.parent = root }

        let canvas = CGRect(x: 0, y: 0, width: 400, height: 200)
        let first = TreeMapLayout.layout(node: root, rect: canvas, colorProvider: { _ in .blue })
        let second = TreeMapLayout.layout(node: root, rect: canvas, colorProvider: { _ in .blue })

        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first.map { $0.node.name }, second.map { $0.node.name })
        XCTAssertEqual(first.map(\.rect), second.map(\.rect))
        XCTAssertTrue(first.allSatisfy { canvas.contains($0.rect) })
        XCTAssertTrue(first.allSatisfy { $0.rect.width >= 2 && $0.rect.height >= 2 })
    }

    func testLayoutTilesTheCanvasWithoutGaps() {
        let root = FileNode(url: URL(fileURLWithPath: "/tmp/root"), name: "root", isDirectory: true, size: 100)
        let folder = FileNode(url: URL(fileURLWithPath: "/tmp/folder"), name: "folder", isDirectory: true, size: 70)
        let inner = FileNode(url: URL(fileURLWithPath: "/tmp/inner"), name: "inner", size: 50)
        let other = FileNode(url: URL(fileURLWithPath: "/tmp/other"), name: "other", size: 20)
        folder.children = [inner, other]
        let file = FileNode(url: URL(fileURLWithPath: "/tmp/file"), name: "file", size: 30)
        root.children = [folder, file]

        let canvas = CGRect(x: 0, y: 0, width: 300, height: 200)
        let rects = TreeMapLayout.layout(node: root, rect: canvas, colorProvider: { _ in .blue })

        let coveredArea = rects.reduce(0.0) { $0 + $1.rect.width * $1.rect.height }
        XCTAssertEqual(coveredArea, canvas.width * canvas.height, accuracy: 0.5)
        XCTAssertEqual(Set(rects.map { $0.node.name }), ["inner", "other", "file"])
    }

    func testSummarizedFolderIsDrawnAsItsOwnLeaf() {
        let root = FileNode(url: URL(fileURLWithPath: "/tmp/root"), name: "root", isDirectory: true, size: 100)
        let repo = FileNode(url: URL(fileURLWithPath: "/tmp/.git"), name: ".git", isDirectory: true, size: 100)
        repo.isSummarized = true
        root.children = [repo]

        let rects = TreeMapLayout.layout(node: root, rect: CGRect(x: 0, y: 0, width: 100, height: 100), colorProvider: { _ in .red })

        XCTAssertEqual(rects.map { $0.node.name }, [".git"])
        XCTAssertEqual(rects.first?.node.kindName, "Summarized Folder")
    }

    func testZeroSizeChildrenDoNotProduceRectangles() {
        let root = FileNode(url: URL(fileURLWithPath: "/tmp/root"), isDirectory: true, size: 10)
        let nonEmpty = FileNode(url: URL(fileURLWithPath: "/tmp/file"), name: "file", size: 10)
        let empty = FileNode(url: URL(fileURLWithPath: "/tmp/empty"), name: "empty", size: 0)
        root.children = [nonEmpty, empty]

        let rects = TreeMapLayout.layout(node: root, rect: CGRect(x: 0, y: 0, width: 100, height: 100), colorProvider: { _ in .red })

        XCTAssertEqual(rects.map { $0.node.name }, ["file"])
    }
}

@MainActor
final class TrashProtectionTests: XCTestCase {
    func testProtectsSystemAndTopLevelUserFolders() {
        let appState = AppState()
        let home = FileManager.default.homeDirectoryForCurrentUser

        XCTAssertTrue(appState.isProtectedFromTrash(URL(fileURLWithPath: "/System/Library"), isDirectory: true))
        XCTAssertTrue(appState.isProtectedFromTrash(home, isDirectory: true))
        XCTAssertTrue(appState.isProtectedFromTrash(home.appendingPathComponent("Documents"), isDirectory: true))
        XCTAssertTrue(appState.isProtectedFromTrash(home.appendingPathComponent("Music"), isDirectory: true))
        XCTAssertTrue(appState.isProtectedFromTrash(home.appendingPathComponent("Library"), isDirectory: true))
        XCTAssertTrue(appState.isProtectedFromTrash(home.appendingPathComponent("Library/Caches"), isDirectory: true))
        XCTAssertFalse(appState.isProtectedFromTrash(home.appendingPathComponent("Library/Caches/com.example.app"), isDirectory: true))
        XCTAssertTrue(appState.isProtectedFromTrash(URL(fileURLWithPath: "/var/db"), isDirectory: true))
        XCTAssertTrue(appState.isProtectedFromTrash(URL(fileURLWithPath: "/etc"), isDirectory: true))
    }

    func testAllowsOrdinaryFoldersAndFiles() {
        let appState = AppState()
        let home = FileManager.default.homeDirectoryForCurrentUser

        XCTAssertFalse(appState.isProtectedFromTrash(home.appendingPathComponent("Projects/old-build"), isDirectory: true))
        XCTAssertFalse(appState.isProtectedFromTrash(home.appendingPathComponent("Documents/large.zip"), isDirectory: false))
    }

    func testConfirmationIsOnlyRequiredForSensitiveFolders() {
        let appState = AppState()
        let home = FileManager.default.homeDirectoryForCurrentUser

        XCTAssertTrue(appState.needsTrashConfirmation(home.appendingPathComponent("Library/Caches/com.example.app"), isDirectory: true))
        XCTAssertTrue(appState.needsTrashConfirmation(home.appendingPathComponent(".ssh"), isDirectory: true))
        XCTAssertTrue(appState.needsTrashConfirmation(home.appendingPathComponent(".config/nvim"), isDirectory: true))
        XCTAssertTrue(appState.needsTrashConfirmation(home.appendingPathComponent("dev"), isDirectory: true))
        XCTAssertFalse(appState.needsTrashConfirmation(home.appendingPathComponent("dev/old-project"), isDirectory: true))
        XCTAssertFalse(appState.needsTrashConfirmation(home.appendingPathComponent("Downloads/big.zip"), isDirectory: false))
    }

    func testDeletionSelectsNextSiblingThenPreviousSibling() {
        let appState = AppState()
        let parent = FileNode(url: URL(fileURLWithPath: "/tmp/parent"), isDirectory: true)
        let first = FileNode(url: URL(fileURLWithPath: "/tmp/parent/first"))
        let second = FileNode(url: URL(fileURLWithPath: "/tmp/parent/second"))
        let third = FileNode(url: URL(fileURLWithPath: "/tmp/parent/third"))
        parent.children = [first, second, third]
        parent.children.forEach { $0.parent = parent }

        XCTAssertTrue(appState.nextSelection(afterDeleting: [second]) === third)
        XCTAssertTrue(appState.nextSelection(afterDeleting: [second, third]) === first)
    }
}
