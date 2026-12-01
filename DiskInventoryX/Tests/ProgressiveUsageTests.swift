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
        for index in 0..<65 {
            let large = temporaryDirectory.appendingPathComponent("folder-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: large, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 16_384).write(to: large.appendingPathComponent("data"))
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
}
