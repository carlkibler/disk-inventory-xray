//
//  ProgressiveUsageTests.swift
//  DiskInventoryXTests
//

import XCTest
@testable import DiskInventoryX

@MainActor
final class ProgressiveUsageTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProgressiveUsageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testModificationDatesArePreservedForFilesAndFolders() async throws {
        let folder = temporaryDirectory.appendingPathComponent("folder", isDirectory: true)
        let file = folder.appendingPathComponent("file")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: file)
        let fileDate = Date(timeIntervalSince1970: 1_600_000_000)
        let folderDate = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.modificationDate: fileDate], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.modificationDate: folderDate], ofItemAtPath: folder.path)

        let scanner = ProgressiveUsageScan(url: temporaryDirectory, usePhysicalSize: false,
                                           showPackageContents: false, diagnosticsEnabled: false)
        var root: UsageFolderSnapshot?
        try await scanner.run { update in
            if let snapshot = update.folders.first(where: { $0.url == self.temporaryDirectory }) {
                root = snapshot
            }
        }
        XCTAssertEqual(try XCTUnwrap(root?.children.first).entry.modificationDate.timeIntervalSince1970,
                       folderDate.timeIntervalSince1970, accuracy: 1)
        var contents: UsageFolderSnapshot?
        try await scanner.inspect(folder) { update in contents = update.folders.first }
        XCTAssertEqual(try XCTUnwrap(contents?.children.first).entry.modificationDate.timeIntervalSince1970,
                       fileDate.timeIntervalSince1970, accuracy: 1)
    }

    func testRecommendedWorkerLimitAccountsForCoreAndMemoryLimits() {
        XCTAssertEqual(ProgressiveUsageScan.recommendedWorkerLimit(activeProcessorCount: 2, physicalMemory: 64 << 30), 1)
        XCTAssertEqual(ProgressiveUsageScan.recommendedWorkerLimit(activeProcessorCount: 6, physicalMemory: 8 << 30), 2)
        XCTAssertEqual(ProgressiveUsageScan.recommendedWorkerLimit(activeProcessorCount: 6, physicalMemory: 64 << 30), 2)
        XCTAssertEqual(ProgressiveUsageScan.recommendedWorkerLimit(activeProcessorCount: 18, physicalMemory: 8 << 30), 2)
        XCTAssertEqual(ProgressiveUsageScan.recommendedWorkerLimit(activeProcessorCount: 18, physicalMemory: 16 << 30), 4)
    }

    func testParallelScanMatchesSerialAccountingAndRows() async throws {
        for branchIndex in 0..<8 {
            let branch = temporaryDirectory.appendingPathComponent("branch-\(branchIndex)", isDirectory: true)
            for folderIndex in 0..<4 {
                let folder = branch.appendingPathComponent("folder-\(folderIndex)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for fileIndex in 0..<(folderIndex == 0 ? 140 : 12) {
                    let size = branchIndex * 100 + folderIndex * 10 + fileIndex + 1
                    try Data(repeating: UInt8(size % 251), count: size)
                        .write(to: folder.appendingPathComponent("file-\(fileIndex)"))
                }
            }
        }

        func scan(workerLimit: Int) async throws -> (UsageFolderSnapshot, UsageScanDiagnostics) {
            let scanner = ProgressiveUsageScan(url: temporaryDirectory, usePhysicalSize: false,
                                               showPackageContents: false, diagnosticsEnabled: true,
                                               workerLimit: workerLimit)
            var finalUpdate: UsageScanUpdate?
            try await scanner.run { update in
                if update.isFinished { finalUpdate = update }
            }
            let update = try XCTUnwrap(finalUpdate)
            let root = try XCTUnwrap(update.folders.first { $0.url == temporaryDirectory })
            return (root, try XCTUnwrap(update.diagnostics))
        }

        let serial = try await scan(workerLimit: 1)
        XCTAssertEqual(serial.1.peakBatchSize, 1)
        for limit in [2, 4] {
            let parallel = try await scan(workerLimit: limit)
            XCTAssertEqual(parallel.1.workerLimit, limit)
            XCTAssertEqual(parallel.1.peakBatchSize, limit)
            XCTAssertEqual(parallel.1.entriesVisited, serial.1.entriesVisited)
            XCTAssertEqual(parallel.1.metadataFailures, 0)
            XCTAssertEqual(parallel.0.folder.coverage, .complete)
            XCTAssertEqual(parallel.0.folder.bytes, serial.0.folder.bytes)
            XCTAssertEqual(parallel.0.children.map(\.entry.path), serial.0.children.map(\.entry.path))
            XCTAssertEqual(parallel.0.children.map(\.bytes), serial.0.children.map(\.bytes))
            XCTAssertEqual(parallel.0.children.map(\.coverage), serial.0.children.map(\.coverage))
        }
    }

    func testPrioritizedFolderPublishesRowsBeforeScanFinishes() async throws {
        let target = try makePrioritizationFixture()
        let scanner = ProgressiveUsageScan(url: temporaryDirectory, usePhysicalSize: false,
                                           showPackageContents: false, diagnosticsEnabled: false,
                                           workerLimit: 4)
        var requested = false
        var publishedBeforeFinish = false
        try await scanner.run { update in
            if !requested, update.folders.contains(where: { snapshot in
                snapshot.children.contains(where: { $0.entry.url == target })
            }) {
                requested = true
                let accepted = await scanner.prioritize(target)
                XCTAssertTrue(accepted)
            }
            if !update.isFinished, update.folders.contains(where: { snapshot in
                snapshot.url == target && snapshot.children.contains(where: { $0.entry.name == "payload" })
            }) {
                publishedBeforeFinish = true
            }
        }
        XCTAssertTrue(requested)
        XCTAssertTrue(publishedBeforeFinish)
    }

    func testCancellingAfterParallelWorkSuppressesTheFinalUpdate() async throws {
        let target = try makePrioritizationFixture()
        let scanner = ProgressiveUsageScan(url: temporaryDirectory, usePhysicalSize: false,
                                           showPackageContents: false, diagnosticsEnabled: true,
                                           workerLimit: 4)
        var watchedTarget = false
        var requestedCancellation = false
        var publishedFinalUpdate = false
        do {
            try await scanner.run { update in
                if update.isFinished { publishedFinalUpdate = true }
                if update.diagnostics?.peakBatchSize == 4 {
                    requestedCancellation = true
                    await scanner.cancel()
                } else if !watchedTarget {
                    watchedTarget = await scanner.prioritize(target)
                } else if update.folders.contains(where: { $0.url == target && $0.isEnumerated }) {
                    // The target is cached. Requesting it again prompts another
                    // progress update after the queued siblings are read in parallel.
                    _ = await scanner.prioritize(target)
                }
            }
            XCTFail("Expected scan to throw after cancellation")
        } catch is CancellationError {
            XCTAssertTrue(requestedCancellation)
            XCTAssertFalse(publishedFinalUpdate)
        }
    }

    func testExcludingTrashedSubtreeWhileItsContentsAreBeingMeasured() async throws {
        let trashed = temporaryDirectory.appendingPathComponent(".Trash", isDirectory: true)
        let nested = trashed.appendingPathComponent("large", isDirectory: true)
        let kept = temporaryDirectory.appendingPathComponent("kept")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 7_000).write(to: kept)
        // More than one directory chunk keeps the trashed subtree active long
        // enough for the callback to exclude its live row mid-scan.
        for index in 0..<300 {
            try Data(repeating: UInt8(index % 251), count: 128)
                .write(to: nested.appendingPathComponent("payload-\(index)"))
        }

        let scanner = ProgressiveUsageScan(url: temporaryDirectory, usePhysicalSize: false,
                                           showPackageContents: false, diagnosticsEnabled: false,
                                           workerLimit: 1)
        var excludedMidScan = false
        var finalRoot: UsageFolderSnapshot?
        var trashRow: UsageScanRow?
        var prioritizedTrash = false
        var prioritizedNested = false
        try await scanner.run { update in
            if update.isFinished {
                finalRoot = update.folders.first { $0.url == self.temporaryDirectory }
            }
            if trashRow == nil,
               let snapshot = update.folders.first(where: { $0.url == self.temporaryDirectory }) {
                trashRow = snapshot.children.first { $0.entry.url == trashed }
            }
            if !prioritizedTrash, trashRow != nil {
                prioritizedTrash = await scanner.prioritize(trashed)
            }
            if !prioritizedNested,
               update.folders.contains(where: { $0.url == trashed && $0.children.contains { $0.entry.url == nested } }) {
                prioritizedNested = await scanner.prioritize(nested)
            }
            guard !excludedMidScan,
                  let trashRow,
                  update.folders.contains(where: { $0.url == nested && !$0.children.isEmpty }) else { return }
            excludedMidScan = true
            await scanner.excludeTrashedSubtrees([trashRow])
        }

        XCTAssertTrue(excludedMidScan, "The .Trash row should be excluded while it is still being measured")
        XCTAssertTrue(prioritizedTrash)
        XCTAssertTrue(prioritizedNested)
        let root = try XCTUnwrap(finalRoot)
        XCTAssertEqual(root.folder.bytes, 7_000)
        XCTAssertEqual(root.children.first(where: { $0.entry.url == kept })?.bytes, 7_000)
        XCTAssertFalse(root.children.contains { $0.entry.url == trashed })
    }

    func testExcludingSubtreePreservesCachedCompletedSiblingAndItsTotals() async throws {
        let completed = temporaryDirectory.appendingPathComponent("completed", isDirectory: true)
        let payload = completed.appendingPathComponent("payload")
        let trashed = temporaryDirectory.appendingPathComponent(".Trash", isDirectory: true)
        let nested = trashed.appendingPathComponent("large", isDirectory: true)
        try FileManager.default.createDirectory(at: completed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 4_000).write(to: payload)
        try Data(repeating: 1, count: 38_400).write(to: nested.appendingPathComponent("payload"))

        let scanner = ProgressiveUsageScan(url: temporaryDirectory, usePhysicalSize: false,
                                           showPackageContents: false, diagnosticsEnabled: false,
                                           workerLimit: 1)
        try await scanner.run { _ in }
        var payloadRow: UsageScanRow?
        try await scanner.inspect(nested) { payloadRow = $0.folders.first?.children.first }
        let removed = try XCTUnwrap(payloadRow)
        await scanner.excludeTrashedSubtrees([removed])
        for folder in [nested, trashed, temporaryDirectory!] {
            var adjusted: UsageFolderSnapshot?
            try await scanner.inspect(folder) { adjusted = $0.folders.first }
            let snapshot = try XCTUnwrap(adjusted)
            XCTAssertEqual(snapshot.folder.bytes, folder == temporaryDirectory ? 4_000 : 0)
            XCTAssertEqual(snapshot.children.reduce(UInt64.zero) { $0 + $1.bytes }, snapshot.folder.bytes)
            XCTAssertFalse(snapshot.children.contains { $0.entry.path == removed.entry.path })
        }

        var cachedSibling: UsageFolderSnapshot?
        try await scanner.inspect(completed) { update in cachedSibling = update.folders.first }
        XCTAssertEqual(try XCTUnwrap(cachedSibling).folder.bytes, 4_000)
        XCTAssertEqual(cachedSibling?.children.first?.entry.url, payload)
    }

    private func makePrioritizationFixture() throws -> URL {
        let target = temporaryDirectory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data([1]).write(to: target.appendingPathComponent("payload"))
        for index in 0..<8 {
            let sibling = temporaryDirectory.appendingPathComponent("sibling-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        }
        return target
    }

    func testPublishesUsefulRowsBeforeScanCompletesAndReportsExactLogicalTotals() async throws {
        let rootURL = temporaryDirectory!
        let project = temporaryDirectory.appendingPathComponent(".build", isDirectory: true)
        let products = project.appendingPathComponent("Products", isDirectory: true)
        let intermediates = project.appendingPathComponent("Intermediates", isDirectory: true)
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: intermediates, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4_096).write(to: products.appendingPathComponent("app"))
        try Data(repeating: 2, count: 1_024).write(to: intermediates.appendingPathComponent("objects"))

        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var firstUsefulUpdate: UsageScanUpdate?
        var finalSnapshots: [String: UsageFolderSnapshot] = [:]
        var didFinish = false
        var diagnostics: UsageScanDiagnostics?
        try await scanner.run { update in
            if !update.isFinished,
               update.folders.contains(where: { $0.url.path == rootURL.path }),
               update.folders.first(where: { $0.url.path == rootURL.path })?.children.isEmpty == false,
               firstUsefulUpdate == nil {
                firstUsefulUpdate = update
            }
            update.folders.forEach { finalSnapshots[$0.url.path] = $0 }
            didFinish = update.isFinished
            diagnostics = update.diagnostics
        }

        let early = try XCTUnwrap(firstUsefulUpdate, "The scanner should publish root children while deeper work remains.")
        XCTAssertFalse(early.isFinished)
        XCTAssertNotNil(early.folders.first { $0.url.path == rootURL.path }?.children.first { $0.entry.name == ".build" })

        XCTAssertTrue(didFinish)
        let root = try XCTUnwrap(finalSnapshots[temporaryDirectory.path])
        XCTAssertEqual(root.folder.bytes, 5_120)
        XCTAssertEqual(root.folder.coverage, .complete)
        XCTAssertEqual(root.children.reduce(UInt64.zero) { $0 + $1.bytes }, 5_120)
        XCTAssertNil(diagnostics)
    }

    func testInspectRevealsOpaqueBuildChildrenAndUsesTheSameSizeAccounting() async throws {
        let build = temporaryDirectory.appendingPathComponent(".build", isDirectory: true)
        let compilationCache = build.appendingPathComponent("CompilationCache.noindex", isDirectory: true)
        let products = build.appendingPathComponent("Products", isDirectory: true)
        try FileManager.default.createDirectory(at: compilationCache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 20_000).write(to: compilationCache.appendingPathComponent("object"))
        try Data(repeating: 4, count: 7_000).write(to: products.appendingPathComponent("app"))

        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        try await scanner.run { _ in }

        var inspectedSnapshots: [String: UsageFolderSnapshot] = [:]
        var didFinishInspection = false
        try await scanner.inspect(build) { update in
            update.folders.forEach { inspectedSnapshots[$0.url.path] = $0 }
            didFinishInspection = update.isFinished
        }

        XCTAssertTrue(didFinishInspection)
        let buildSnapshot = try XCTUnwrap(inspectedSnapshots[build.path])
        XCTAssertEqual(buildSnapshot.folder.bytes, 27_000)
        XCTAssertEqual(buildSnapshot.children.map(\.entry.name).sorted(), ["CompilationCache.noindex", "Products"])
        XCTAssertEqual(buildSnapshot.children.reduce(UInt64.zero) { $0 + $1.bytes }, 27_000)
        XCTAssertTrue(buildSnapshot.isEnumerated)
    }

    func testHardLinkNamesHaveStablePathAttributedTotalsAcrossFolderInspection() async throws {
        let first = temporaryDirectory.appendingPathComponent("first", isDirectory: true)
        let second = temporaryDirectory.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let payload = first.appendingPathComponent("payload")
        try Data(repeating: 5, count: 32_768).write(to: payload)
        try FileManager.default.linkItem(at: payload, to: second.appendingPathComponent("alias"))

        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var finalSnapshots: [String: UsageFolderSnapshot] = [:]
        var didFinish = false
        try await scanner.run { update in
            update.folders.forEach { finalSnapshots[$0.url.path] = $0 }
            didFinish = update.isFinished
        }

        XCTAssertTrue(didFinish)
        let root = try XCTUnwrap(finalSnapshots[temporaryDirectory.path])
        XCTAssertEqual(root.folder.bytes, 65_536)

        var inspectedSnapshots: [String: UsageFolderSnapshot] = [:]
        var didFinishInspection = false
        try await scanner.inspect(second) { update in
            update.folders.forEach { inspectedSnapshots[$0.url.path] = $0 }
            didFinishInspection = update.isFinished
        }
        XCTAssertTrue(didFinishInspection)
        let secondSnapshot = try XCTUnwrap(inspectedSnapshots[second.path])
        XCTAssertEqual(secondSnapshot.folder.bytes, 32_768)
        XCTAssertEqual(secondSnapshot.children.first?.entry.name, "alias")
    }

    func testSkipsSymlinkSubtreesAndDiagnosticsAreOptIn() async throws {
        let target = temporaryDirectory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data(repeating: 6, count: 16_384).write(to: target.appendingPathComponent("payload"))
        try FileManager.default.createSymbolicLink(
            at: temporaryDirectory.appendingPathComponent("linked"),
            withDestinationURL: target
        )

        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: true
        )
        var snapshots: [String: UsageFolderSnapshot] = [:]
        var finalUpdate: UsageScanUpdate?
        try await scanner.run { update in
            update.folders.forEach { snapshots[$0.url.path] = $0 }
            if update.isFinished {
                finalUpdate = update
            }
        }

        let result = try XCTUnwrap(finalUpdate)
        let root = try XCTUnwrap(snapshots[temporaryDirectory.path])
        let linked = try XCTUnwrap(root.children.first { $0.entry.name == "linked" })
        XCTAssertFalse(snapshots.keys.contains { $0.hasPrefix(linked.entry.url.path + "/") })
        XCTAssertNotNil(result.diagnostics?.report)
        XCTAssertEqual(result.diagnostics?.entriesVisited, 3)

        let quietScanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var quietDiagnostics: UsageScanDiagnostics?
        try await quietScanner.run { update in
            quietDiagnostics = update.diagnostics
        }
        XCTAssertNil(quietDiagnostics)
    }

    func testAppStateScanEntryPointBuildsTheBrowsableUsageTree() async throws {
        let previousSetting = UserDefaults.standard.object(forKey: "showPhysicalSize")
        defer {
            if let previousSetting {
                UserDefaults.standard.set(previousSetting, forKey: "showPhysicalSize")
            } else {
                UserDefaults.standard.removeObject(forKey: "showPhysicalSize")
            }
        }

        let build = temporaryDirectory.appendingPathComponent(".build", isDirectory: true)
        let output = build.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 321).write(to: output.appendingPathComponent("artifact"))

        let appState = AppState()
        appState.showPhysicalSize = false
        await appState.scan(url: temporaryDirectory)

        let root = try XCTUnwrap(appState.rootNode)
        let buildNode = try XCTUnwrap(root.children.first { $0.name == ".build" })
        XCTAssertFalse(buildNode.hasLoadedContents)
        XCTAssertTrue(buildNode.children.isEmpty)
        XCTAssertEqual(buildNode.size, 321)
        appState.inspect(buildNode)
        let buildLoaded = await waitUntil { buildNode.hasLoadedContents }
        XCTAssertTrue(buildLoaded)
        let outputNode = try XCTUnwrap(buildNode.children.first { $0.name == "out" })
        appState.inspect(outputNode)
        let outputLoaded = await waitUntil { outputNode.hasLoadedContents }
        XCTAssertTrue(outputLoaded)
        XCTAssertEqual(outputNode.children.first?.name, "artifact")
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testLateLargeFileAndFolderRemainInLargestVisibleChildren() async throws {
        for index in 0..<499 {
            try Data([UInt8(index % 251)])
                .write(to: temporaryDirectory.appendingPathComponent(String(format: "small-%03d", index)))
        }
        let lateLargeFile = temporaryDirectory.appendingPathComponent("z-late-large-file")
        try Data(repeating: 8, count: 1_048_576).write(to: lateLargeFile)
        let lateLargeFolder = temporaryDirectory.appendingPathComponent("zz-late-large-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: lateLargeFolder, withIntermediateDirectories: true)
        try Data(repeating: 9, count: 1_048_576).write(to: lateLargeFolder.appendingPathComponent("payload"))

        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )
        var snapshots: [String: UsageFolderSnapshot] = [:]
        var didFinish = false
        try await scanner.run { update in
            update.folders.forEach { snapshots[$0.url.path] = $0 }
            didFinish = update.isFinished
        }

        XCTAssertTrue(didFinish)
        let root = try XCTUnwrap(snapshots[temporaryDirectory.path])
        XCTAssertEqual(root.folder.bytes, 2 * 1_048_576 + 499)
        XCTAssertEqual(root.children.count, 500)
        XCTAssertTrue(root.children.contains { $0.entry.url.path == lateLargeFile.path })
        XCTAssertTrue(root.children.contains { $0.entry.url.path == lateLargeFolder.path })
        XCTAssertEqual(root.omittedCount, 1)
        XCTAssertEqual(root.omittedBytes, 1)
        XCTAssertEqual(root.children.reduce(UInt64.zero) { $0 + $1.bytes } + root.omittedBytes, root.folder.bytes)

        let removed = try XCTUnwrap(root.children.first { $0.entry.url == lateLargeFile })
        await scanner.excludeTrashedSubtrees([removed])
        let adjusted = await scanner.currentUpdate(finished: true)
        let remaining = try XCTUnwrap(adjusted.folders.first)
        XCTAssertEqual(remaining.omittedCount, 1)
        XCTAssertEqual(remaining.omittedBytes, 1)
        XCTAssertEqual(remaining.folder.bytes, 1_048_576 + 499)
    }

    func testCancellationStopsProgressiveScan() async throws {
        for index in 0..<1_500 {
            try Data(repeating: 0, count: 32)
                .write(to: temporaryDirectory.appendingPathComponent("item-\(index)"))
        }
        let scanner = ProgressiveUsageScan(
            url: temporaryDirectory,
            usePhysicalSize: false,
            showPackageContents: false,
            diagnosticsEnabled: false
        )

        var scanTask: Task<Void, Error>!
        scanTask = Task {
            try await scanner.run { update in
                if !update.isFinished {
                    scanTask.cancel()
                }
            }
        }
        do {
            try await scanTask.value
            XCTFail("A cancelled scan should propagate cancellation.")
        } catch is CancellationError {
        }
    }

    func testAppStateCanInspectAnEvictedBreakdownWithoutChangingItsParentTotal() async throws {
        let cold = temporaryDirectory.appendingPathComponent("small-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: cold, withIntermediateDirectories: false)
        try Data([1]).write(to: cold.appendingPathComponent("small-file"))
        // More large folders than the scan retains, grouped so each level stays a short list.
        for index in 0...ProgressiveUsageScan.cachedFolderLimit {
            let large = temporaryDirectory.appendingPathComponent("group-\(index % 8)/folder-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: large, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 8_192).write(to: large.appendingPathComponent("data"))
        }

        let state = AppState()
        await state.scan(url: temporaryDirectory)
        let root = try XCTUnwrap(state.rootNode)
        let initialTotal = root.size
        let small = try XCTUnwrap(root.children.first { $0.name == "small-folder" })
        state.inspect(small)
        let loaded = await waitUntil { small.hasLoadedContents && !state.isInspecting }
        XCTAssertTrue(loaded)
        XCTAssertEqual(small.children.first?.name, "small-file")
        XCTAssertEqual(root.size, initialTotal)
    }

    func testFolderWithUnreadableContentsOpensFromTheRetainedBreakdown() async throws {
        let projects = temporaryDirectory.appendingPathComponent("projects", isDirectory: true)
        let locked = projects.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let notes = projects.appendingPathComponent("notes")
        try Data(repeating: 1, count: 100).write(to: notes)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }

        let state = AppState()
        await state.scan(url: temporaryDirectory)
        XCTAssertEqual(state.unreadableItemCount, 1)
        let node = try XCTUnwrap(state.rootNode?.children.first { $0.name == "projects" })
        XCTAssertTrue(node.isSizeIncomplete)
        XCTAssertFalse(node.isUnreadable)

        // A second walk of the folder would no longer find this file.
        try FileManager.default.removeItem(at: notes)
        state.inspect(node)
        let loaded = await waitUntil { node.hasLoadedContents && !state.isInspecting }
        XCTAssertTrue(loaded)
        XCTAssertEqual(node.children.map(\.name).sorted(), ["locked", "notes"])
        XCTAssertEqual(node.children.first { $0.name == "locked" }?.isUnreadable, true)
    }

    func testFoldersWithOpaqueNamesGetFriendlyNames() {
        func name(_ relative: String) -> String? {
            FileNode.friendlyName(forPath: "/Users/sam/" + relative, home: "/Users/sam")
        }
        XCTAssertEqual(name("Library/Mobile Documents"), "iCloud files synced to this Mac")
        XCTAssertEqual(name("Library/Mobile Documents/com~apple~CloudDocs"), "iCloud Drive")
        XCTAssertEqual(name("Library/Mobile Documents/iCloud~md~obsidian"), "obsidian (iCloud)")
        XCTAssertEqual(name("Library/CloudStorage/GoogleDrive-sam@example.com"), "Google Drive (sam@example.com)")
        XCTAssertEqual(name("Library/CloudStorage/Dropbox"), "Dropbox")
        XCTAssertNil(name("Documents"))
        XCTAssertNil(FileNode.friendlyName(forPath: "/Users/other/Library/Caches", home: "/Users/sam"))
    }

    func testFileListSortsByTheChosenColumnAndKeepsCombinedRowLast() {
        let small = FileNode(url: URL(fileURLWithPath: "/t/beta.txt"), size: 10)
        let large = FileNode(url: URL(fileURLWithPath: "/t/Alpha"), isDirectory: true, size: 30)
        let middle = FileNode(url: URL(fileURLWithPath: "/t/gamma.txt"), size: 20)
        let combined = FileNode(url: URL(fileURLWithPath: "/t/<Other items>"), name: "Other items (4)", size: 99, type: .summary)
        let nodes = [combined, small, middle, large]

        XCTAssertEqual(FileOutlineView.sorted(nodes, by: .size, ascending: false).map(\.name),
                       ["Alpha", "gamma.txt", "beta.txt", "Other items (4)"])
        XCTAssertEqual(FileOutlineView.sorted(nodes, by: .name, ascending: true).map(\.name),
                       ["Alpha", "beta.txt", "gamma.txt", "Other items (4)"])
        XCTAssertEqual(FileOutlineView.sorted(nodes, by: .name, ascending: false).map(\.name),
                       ["gamma.txt", "beta.txt", "Alpha", "Other items (4)"])
    }
}
