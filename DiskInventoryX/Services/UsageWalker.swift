//
//  UsageWalker.swift
//  DiskInventoryX
//
//  Incremental, metadata-only directory enumeration for disk usage scans.
//

import Darwin
import Foundation

struct UsageEntry: Sendable {
    let path: String
    let name: String
    let isDirectory: Bool
    let isPackage: Bool
    let canInspect: Bool
    let canMeasure: Bool
    let bytes: UInt64
    let modificationDate: Date

    fileprivate let device: dev_t
    fileprivate let inode: ino_t

    var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }

    func stillIdentifiesSameItem() -> Bool {
        var current = stat()
        guard lstat(path, &current) == 0 else { return false }
        return current.st_dev == device
            && current.st_ino == inode
            && ((current.st_mode & S_IFMT) == S_IFDIR) == isDirectory
    }
}

struct UsageWalkMetrics: Sendable {
    var entries = 0
    var files = 0
    var directories = 0
    var failures = 0
    var skippedVolumeEntries = 0
    var skippedScopeEntries = 0

    mutating func add(_ other: UsageWalkMetrics) {
        entries += other.entries
        files += other.files
        directories += other.directories
        failures += other.failures
        skippedVolumeEntries += other.skippedVolumeEntries
        skippedScopeEntries += other.skippedScopeEntries
    }
}

struct UsageChunk: Sendable {
    let entries: [UsageEntry]
    let metrics: UsageWalkMetrics
    let isFinished: Bool
}

enum UsageWalkerError: Error {
    case notDirectory(URL)
    case changedDuringScan(URL)
    case cannotOpen(URL, Int32)
}

extension UsageWalkerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .notDirectory(let url):
            return "\(url.lastPathComponent) is no longer a folder."
        case .changedDuringScan(let url):
            return "\(url.lastPathComponent) changed while it was being scanned."
        case .cannotOpen(let url, let code):
            let errorCode = POSIXErrorCode(rawValue: code) ?? .EIO
            return "Could not read \(url.lastPathComponent). \(POSIXError(errorCode).localizedDescription)"
        }
    }
}

/// Reads directory-entry metadata without opening file contents. Each pathname is
/// accounted independently, which matches tree views where hard-linked names appear
/// beneath each of their parent folders.
struct UsageWalker: Sendable {
    let root: UsageEntry

    private let usePhysicalSize: Bool
    private let restrictToVolume: Bool
    private let showPackageContents: Bool
    private let excludedHomeLibraryPaths: Set<String>
    private let allowedVolumeDevices: Set<dev_t>

    init(
        root url: URL,
        usePhysicalSize: Bool,
        restrictToVolume: Bool,
        showPackageContents: Bool = false
    ) throws {
        let standardizedURL = url.standardizedFileURL
        let metadata = try Self.metadata(
            at: standardizedURL,
            usePhysicalSize: usePhysicalSize,
            showPackageContents: showPackageContents
        )
        guard metadata.isDirectory else {
            throw UsageWalkerError.notDirectory(standardizedURL)
        }

        self.root = metadata
        self.usePhysicalSize = usePhysicalSize
        self.restrictToVolume = restrictToVolume
        self.showPackageContents = showPackageContents
        self.allowedVolumeDevices = Self.volumeDevices(for: metadata, restrictToVolume: restrictToVolume)
        let homeLibrary = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .standardizedFileURL.path
        self.excludedHomeLibraryPaths = [
            homeLibrary,
            "/System/Volumes/Data" + homeLibrary
        ]
    }

    func makeCursor(for directory: UsageEntry) throws -> UsageDirectoryCursor {
        guard directory.isDirectory else {
            throw UsageWalkerError.notDirectory(directory.url)
        }

        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw UsageWalkerError.cannotOpen(directory.url, errno)
        }

        var openedMetadata = stat()
        guard fstat(descriptor, &openedMetadata) == 0 else {
            let error = errno
            close(descriptor)
            throw UsageWalkerError.cannotOpen(directory.url, error)
        }
        guard openedMetadata.st_dev == directory.device,
              openedMetadata.st_ino == directory.inode else {
            close(descriptor)
            throw UsageWalkerError.changedDuringScan(directory.url)
        }

        guard let stream = fdopendir(descriptor) else {
            let error = errno
            close(descriptor)
            throw UsageWalkerError.cannotOpen(directory.url, error)
        }

        return UsageDirectoryCursor(
            stream: stream,
            parent: directory,
            excludedChildNames: excludedChildNames(in: directory.path),
            allowedVolumeDevices: allowedVolumeDevices,
            usePhysicalSize: usePhysicalSize,
            restrictToVolume: restrictToVolume,
            showPackageContents: showPackageContents
        )
    }

    private static func volumeDevices(for root: UsageEntry, restrictToVolume: Bool) -> Set<dev_t> {
        guard restrictToVolume, root.path == "/" else { return [root.device] }

        var devices: Set<dev_t> = [root.device]
        var dataVolume = stat()
        if lstat("/System/Volumes/Data", &dataVolume) == 0,
           (dataVolume.st_mode & S_IFMT) == S_IFDIR {
            devices.insert(dataVolume.st_dev)
        }
        return devices
    }

    private func excludedChildNames(in path: String) -> Set<String> {
        var names: Set<String> = []

        if path == "/" {
            names.formUnion(["Network", "Volumes", ".file", ".nofollow", ".resolve", ".vol"])
        } else if path == "/System" {
            names.insert("Volumes")
        }

        if excludedHomeLibraryPaths.contains(path) || Self.isUsersLibraryPath(path) {
            names.formUnion(["CloudStorage", "Mobile Documents"])
        }
        return names
    }

    private static func isUsersLibraryPath(_ path: String) -> Bool {
        isAccountLibraryPath(path, usersPrefix: "/Users/")
            || isAccountLibraryPath(path, usersPrefix: "/System/Volumes/Data/Users/")
    }

    private static func isAccountLibraryPath(_ path: String, usersPrefix: String) -> Bool {
        guard path.hasPrefix(usersPrefix), path.hasSuffix("/Library") else { return false }
        let accountName = path.dropFirst(usersPrefix.count).dropLast("/Library".count)
        return !accountName.isEmpty && !accountName.contains("/")
    }

    private static func metadata(
        at url: URL,
        usePhysicalSize: Bool,
        showPackageContents: Bool
    ) throws -> UsageEntry {
        var item = stat()
        guard lstat(url.path, &item) == 0 else {
            throw UsageWalkerError.cannotOpen(url, errno)
        }

        let isDirectory = (item.st_mode & S_IFMT) == S_IFDIR
        let isSymbolicLink = (item.st_mode & S_IFMT) == S_IFLNK
        let isPackage: Bool
        if isDirectory && !isSymbolicLink {
            isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
        } else {
            isPackage = false
        }

        let byteCount: UInt64
        if isDirectory {
            // Directory inode blocks are not charged into folder totals. Descendant
            // file entries provide the tree's user-facing size.
            byteCount = 0
        } else if usePhysicalSize {
            byteCount = Self.allocatedBytes(item.st_blocks)
        } else {
            byteCount = UInt64(max(0, item.st_size))
        }

        return UsageEntry(
            path: url.path,
            name: url.lastPathComponent,
            isDirectory: isDirectory,
            isPackage: isPackage,
            canInspect: isDirectory && (!isPackage || showPackageContents),
            canMeasure: isDirectory,
            bytes: byteCount,
            modificationDate: Date(timeIntervalSince1970: TimeInterval(item.st_mtimespec.tv_sec) + TimeInterval(item.st_mtimespec.tv_nsec) / 1_000_000_000),
            device: item.st_dev,
            inode: item.st_ino
        )
    }

    private static func allocatedBytes(_ blockCount: blkcnt_t) -> UInt64 {
        let blocks = UInt64(max(0, blockCount))
        let bytes = blocks.multipliedReportingOverflow(by: UInt64(Darwin512ByteBlocks))
        return bytes.overflow ? UInt64.max : bytes.partialValue
    }
}

/// A resumable directory listing. Each call is bounded by `maximumEntries`, so the
/// scan scheduler can yield between chunks and move a user-opened folder to the front.
final class UsageDirectoryCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: UnsafeMutablePointer<DIR>?
    private let parent: UsageEntry
    private let excludedChildNames: Set<String>
    private let allowedVolumeDevices: Set<dev_t>
    private let usePhysicalSize: Bool
    private let restrictToVolume: Bool
    private let showPackageContents: Bool
    private var finished = false

    fileprivate init(
        stream: UnsafeMutablePointer<DIR>,
        parent: UsageEntry,
        excludedChildNames: Set<String>,
        allowedVolumeDevices: Set<dev_t>,
        usePhysicalSize: Bool,
        restrictToVolume: Bool,
        showPackageContents: Bool
    ) {
        self.stream = stream
        self.parent = parent
        self.excludedChildNames = excludedChildNames
        self.allowedVolumeDevices = allowedVolumeDevices
        self.usePhysicalSize = usePhysicalSize
        self.restrictToVolume = restrictToVolume
        self.showPackageContents = showPackageContents
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard let stream else { return }
        finish(stream)
    }

    func next(maximumEntries: Int) throws -> UsageChunk {
        lock.lock()
        defer { lock.unlock() }

        guard maximumEntries > 0 else {
            return UsageChunk(entries: [], metrics: UsageWalkMetrics(), isFinished: finished)
        }
        guard let stream, !finished else {
            return UsageChunk(entries: [], metrics: UsageWalkMetrics(), isFinished: true)
        }

        var entries: [UsageEntry] = []
        entries.reserveCapacity(maximumEntries)
        var metrics = UsageWalkMetrics()
        var attempts = 0
        let descriptor = dirfd(stream)
        let childPathPrefix = parent.path == "/" ? "/" : parent.path + "/"

        while attempts < maximumEntries {
            errno = 0
            guard let directoryEntry = readdir(stream) else {
                if errno != 0 {
                    metrics.failures += 1
                }
                finish(stream)
                break
            }

            let nameLength = Int(directoryEntry.pointee.d_namlen)
            attempts += 1
            guard nameLength > 0, nameLength < Int(MAXPATHLEN) else {
                metrics.failures += 1
                continue
            }
            let name = withUnsafePointer(to: &directoryEntry.pointee.d_name) { pointer in
                String(bytes: UnsafeRawBufferPointer(start: pointer, count: nameLength), encoding: .utf8)
            }
            guard let name else {
                metrics.failures += 1
                continue
            }
            guard name != ".", name != ".." else { continue }
            metrics.entries += 1
            guard !excludedChildNames.contains(name) else {
                metrics.skippedScopeEntries += 1
                continue
            }
            var item = stat()
            guard fstatat(descriptor, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
                metrics.failures += 1
                continue
            }

            if restrictToVolume && !allowedVolumeDevices.contains(item.st_dev) {
                metrics.skippedVolumeEntries += 1
                continue
            }

            let isDirectory = (item.st_mode & S_IFMT) == S_IFDIR
            let path = childPathPrefix + name
            let isPackage: Bool
            if isDirectory {
                let childURL = URL(fileURLWithPath: path, isDirectory: true)
                isPackage = (try? childURL.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
            } else {
                isPackage = false
            }

            let bytes: UInt64
            if isDirectory {
                bytes = 0
                metrics.directories += 1
            } else {
                bytes = usePhysicalSize ? Self.allocatedBytes(item.st_blocks) : UInt64(max(0, item.st_size))
                metrics.files += 1
            }

            entries.append(UsageEntry(
                path: path,
                name: name,
                isDirectory: isDirectory,
                isPackage: isPackage,
                canInspect: isDirectory && (!isPackage || showPackageContents),
                canMeasure: isDirectory,
                bytes: bytes,
                modificationDate: Date(timeIntervalSince1970: TimeInterval(item.st_mtimespec.tv_sec) + TimeInterval(item.st_mtimespec.tv_nsec) / 1_000_000_000),
                device: item.st_dev,
                inode: item.st_ino
            ))
        }

        return UsageChunk(entries: entries, metrics: metrics, isFinished: finished)
    }

    private func finish(_ stream: UnsafeMutablePointer<DIR>) {
        closedir(stream)
        self.stream = nil
        finished = true
    }

    private static func allocatedBytes(_ blockCount: blkcnt_t) -> UInt64 {
        let blocks = UInt64(max(0, blockCount))
        let bytes = blocks.multipliedReportingOverflow(by: UInt64(Darwin512ByteBlocks))
        return bytes.overflow ? UInt64.max : bytes.partialValue
    }

}

private let Darwin512ByteBlocks = 512
