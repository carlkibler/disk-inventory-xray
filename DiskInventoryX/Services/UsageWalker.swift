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
    let isDataless: Bool
    let bytes: UInt64
    let modificationDate: Date

    fileprivate let device: dev_t
    fileprivate let inode: ino_t

    var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }

    func stillIdentifiesSameItem() -> Bool {
        (try? UsageWalker.withoutDownloading {
            var current = stat()
            guard lstat(path, &current) == 0 else { return false }
            return current.st_dev == device
                && current.st_ino == inode
                && ((current.st_mode & S_IFMT) == S_IFDIR) == isDirectory
        }) ?? false
    }
}

struct UsageWalkMetrics: Sendable {
    var entries = 0
    var files = 0
    var directories = 0
    var failures = 0
    var skippedVolumeEntries = 0
    var skippedScopeEntries = 0
    var skippedCloudDirectories = 0

    mutating func add(_ other: UsageWalkMetrics) {
        entries += other.entries
        files += other.files
        directories += other.directories
        failures += other.failures
        skippedVolumeEntries += other.skippedVolumeEntries
        skippedScopeEntries += other.skippedScopeEntries
        skippedCloudDirectories += other.skippedCloudDirectories
    }
}

struct UsageChunk: Sendable {
    let entries: [UsageEntry]
    /// Bytes from files inside a hidden bundle, without per-file rows.
    let hiddenFileBytes: UInt64
    let metrics: UsageWalkMetrics
    let isFinished: Bool
}

enum UsageWalkerError: Error {
    case notDirectory(URL)
    case changedDuringScan(URL)
    case cannotOpen(URL, Int32)
    case cloudFolder(URL)
    case unsupportedVolume(URL)
    case cannotReadLocalStorage
    case cannotPreventDownloads
}

extension UsageWalkerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .notDirectory(let url):
            return "\(url.lastPathComponent) is no longer a folder."
        case .changedDuringScan(let url):
            return "\(url.lastPathComponent) changed while it was being scanned."
        case .cannotOpen(let url, let code):
            if code == EDEADLK { return "Could not read \(url.lastPathComponent) without downloading cloud contents." }
            let errorCode = POSIXErrorCode(rawValue: code) ?? .EIO
            return "Could not read \(url.lastPathComponent). \(POSIXError(errorCode).localizedDescription)"
        case .cloudFolder(let url):
            return "\(url.lastPathComponent) is online only. Make it available locally to scan it."
        case .unsupportedVolume(let url):
            return "\(url.lastPathComponent) is on a network or unsupported volume. Choose a folder on a local disk."
        case .cannotReadLocalStorage:
            return "Could not determine which volumes are local."
        case .cannotPreventDownloads:
            return "Could not prevent cloud downloads while scanning."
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
    private let allowedVolumeDevices: Set<dev_t>
    private let mountedChildren: [String: Set<String>]
    private let resolvedRootPath: String

    init(
        root url: URL,
        usePhysicalSize: Bool,
        restrictToVolume: Bool,
        showPackageContents: Bool = false
    ) throws {
        let standardizedURL = url.standardizedFileURL
        let mounts = try UsageMountTable.current()
        guard mounts.allowsScan(at: standardizedURL.path) else {
            throw UsageWalkerError.unsupportedVolume(standardizedURL)
        }
        let (metadata, devices, resolvedPath) = try Self.withoutDownloading {
            let resolvedPath = try mounts.checkedRootPath(standardizedURL)
            let metadata = try Self.metadata(
                at: standardizedURL, resolvedPath: resolvedPath,
                usePhysicalSize: usePhysicalSize, showPackageContents: showPackageContents
            )
            return (metadata, Self.volumeDevices(for: metadata, restrictToVolume: restrictToVolume), resolvedPath)
        }
        guard metadata.isDirectory else {
            throw UsageWalkerError.notDirectory(standardizedURL)
        }

        self.root = metadata
        self.usePhysicalSize = usePhysicalSize
        self.restrictToVolume = restrictToVolume
        self.showPackageContents = showPackageContents
        self.allowedVolumeDevices = devices
        self.resolvedRootPath = resolvedPath
        var mountedChildren = mounts.childrenToSkip(under: standardizedURL.path, restrictToVolume: restrictToVolume)
        if resolvedPath != standardizedURL.path {
            for (parent, names) in mounts.childrenToSkip(under: resolvedPath, restrictToVolume: restrictToVolume) {
                let relative = parent.dropFirst(resolvedPath.count).drop(while: { $0 == "/" })
                let aliasParent = relative.isEmpty
                    ? standardizedURL.path
                    : (standardizedURL.path as NSString).appendingPathComponent(String(relative))
                mountedChildren[aliasParent, default: []].formUnion(names)
            }
        }
        self.mountedChildren = mountedChildren
    }

    func readDirectoryChunk(
        for directory: UsageEntry, continuing existing: UsageDirectoryCursor? = nil,
        maximumEntries: Int, timed: Bool = false
    ) throws -> (cursor: UsageDirectoryCursor, chunk: UsageChunk, elapsed: TimeInterval) {
        try Self.withoutDownloading {
            let cursor = try existing ?? openCursor(for: directory)
            let start = timed ? ProcessInfo.processInfo.systemUptime : 0
            let chunk = cursor.read(maximumEntries: maximumEntries)
            let elapsed = timed ? ProcessInfo.processInfo.systemUptime - start : 0
            return (cursor, chunk, elapsed)
        }
    }

    private func openCursor(for directory: UsageEntry) throws -> UsageDirectoryCursor {
        guard directory.isDirectory else {
            throw UsageWalkerError.notDirectory(directory.url)
        }
        guard !directory.isDataless else { throw UsageWalkerError.cloudFolder(directory.url) }

        let openedPath: String
        if root.path == resolvedRootPath {
            openedPath = directory.path
        } else {
            let relative = directory.path.dropFirst(root.path.count).drop(while: { $0 == "/" })
            openedPath = relative.isEmpty
                ? resolvedRootPath
                : (resolvedRootPath as NSString).appendingPathComponent(String(relative))
        }
        let descriptor = open(openedPath, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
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

        return UsageDirectoryCursor(
            descriptor: descriptor,
            parent: directory,
            openedPath: openedPath,
            excludedChildNames: excludedChildNames(in: directory.path),
            mountedChildNames: mountedChildren[directory.path] ?? [],
            allowedVolumeDevices: allowedVolumeDevices,
            usePhysicalSize: usePhysicalSize,
            restrictToVolume: restrictToVolume,
            showPackageContents: showPackageContents,
            showsChildRows: directory.canInspect || directory.path == root.path
        )
    }

    /// The policy is thread-local. Keep the protected operation synchronous so
    /// Swift tasks cannot resume on another thread before the policy is restored.
    static func withoutDownloading<T>(_ operation: () throws -> T) throws -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        guard previous >= 0 else { throw UsageWalkerError.cannotPreventDownloads }
        if previous == IOPOL_MATERIALIZE_DATALESS_FILES_OFF { return try operation() }
        guard setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw UsageWalkerError.cannotPreventDownloads
        }
        defer { _ = setiopolicy_np(type, scope, previous) }
        return try operation()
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

        return names
    }

    private static func metadata(
        at url: URL,
        resolvedPath: String,
        usePhysicalSize: Bool,
        showPackageContents: Bool
    ) throws -> UsageEntry {
        var item = stat()
        guard lstat(resolvedPath, &item) == 0 else {
            throw UsageWalkerError.cannotOpen(url, errno)
        }

        let isDirectory = (item.st_mode & S_IFMT) == S_IFDIR
        let isDataless = item.st_flags & UInt32(SF_DATALESS) != 0
        if isDirectory && isDataless { throw UsageWalkerError.cloudFolder(url) }
        let isSymbolicLink = (item.st_mode & S_IFMT) == S_IFLNK
        let isPackage: Bool
        if isDirectory && !isSymbolicLink {
            let resolvedURL = URL(fileURLWithPath: resolvedPath, isDirectory: true)
            isPackage = (try? resolvedURL.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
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
            isDataless: isDataless,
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
///
/// Entries and their metadata arrive together from `getattrlistbulk`, a few hundred per
/// system call, instead of one `fstatat` per file.
final class UsageDirectoryCursor: @unchecked Sendable {
    private static let bufferSize = 64 * 1_024

    private let lock = NSLock()
    private var descriptor: Int32?
    private let parent: UsageEntry
    private let openedPath: String
    private let excludedChildNames: Set<String>
    private let mountedChildNames: Set<String>
    private let allowedVolumeDevices: Set<dev_t>
    private let usePhysicalSize: Bool
    private let restrictToVolume: Bool
    private let showPackageContents: Bool
    private let showsChildRows: Bool
    private var finished = false

    fileprivate init(
        descriptor: Int32,
        parent: UsageEntry,
        openedPath: String,
        excludedChildNames: Set<String>,
        mountedChildNames: Set<String>,
        allowedVolumeDevices: Set<dev_t>,
        usePhysicalSize: Bool,
        restrictToVolume: Bool,
        showPackageContents: Bool,
        showsChildRows: Bool
    ) {
        self.descriptor = descriptor
        self.parent = parent
        self.openedPath = openedPath
        self.excludedChildNames = excludedChildNames
        self.mountedChildNames = mountedChildNames
        self.allowedVolumeDevices = allowedVolumeDevices
        self.usePhysicalSize = usePhysicalSize
        self.restrictToVolume = restrictToVolume
        self.showPackageContents = showPackageContents
        self.showsChildRows = showsChildRows
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        finish()
    }

    fileprivate func read(maximumEntries: Int) -> UsageChunk {
        lock.lock()
        defer { lock.unlock() }

        guard maximumEntries > 0 else {
            return UsageChunk(entries: [], hiddenFileBytes: 0, metrics: UsageWalkMetrics(), isFinished: finished)
        }
        guard let descriptor, !finished else {
            return UsageChunk(entries: [], hiddenFileBytes: 0, metrics: UsageWalkMetrics(), isFinished: true)
        }

        var entries: [UsageEntry] = []
        if showsChildRows { entries.reserveCapacity(maximumEntries) }
        var hiddenFileBytes: UInt64 = 0
        var metrics = UsageWalkMetrics()
        var attempts = 0
        let childPathPrefix = parent.path == "/" ? "/" : parent.path + "/"
        let openedPathPrefix = openedPath == "/" ? "/" : openedPath + "/"

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FNDRINFO) | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        let sizeAttribute = usePhysicalSize ? ATTR_FILE_ALLOCSIZE : ATTR_FILE_DATALENGTH
        request.fileattr = attrgroup_t(sizeAttribute)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 8)
        defer { buffer.deallocate() }

        // A system call returns as many entries as fit, so a chunk can run slightly long.
        while attempts < maximumEntries {
            let count = getattrlistbulk(descriptor, &request, buffer, Self.bufferSize, 0)
            guard count > 0 else {
                if count < 0 {
                    if errno == EDEADLK { metrics.skippedCloudDirectories += 1 } else { metrics.failures += 1 }
                }
                finish()
                break
            }

            var record = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                attempts += 1
                var field = record + MemoryLayout<UInt32>.size
                record += Int(record.loadUnaligned(as: UInt32.self))
                func next<T>(_ type: T.Type) -> T {
                    defer { field += MemoryLayout<T>.size }
                    return field.loadUnaligned(as: type)
                }

                // Attributes follow in a fixed order, and only the returned ones are present.
                let returned = next(attribute_set_t.self)
                func has(_ attribute: Int32) -> Bool { returned.commonattr & attrgroup_t(attribute) != 0 }
                let error = has(ATTR_CMN_ERROR) ? next(UInt32.self) : 0
                var name: String?
                if has(ATTR_CMN_NAME) {
                    let reference = field.loadUnaligned(as: attrreference_t.self)
                    let length = Int(reference.attr_length) - 1
                    if length > 0, length < Int(MAXPATHLEN) {
                        let bytes = UnsafeRawBufferPointer(start: field + Int(reference.attr_dataoffset), count: length)
                        name = String(bytes: bytes, encoding: .utf8)
                    }
                    field += MemoryLayout<attrreference_t>.size
                }
                guard let name else {
                    metrics.failures += 1
                    continue
                }
                metrics.entries += 1
                guard !excludedChildNames.contains(name) else {
                    metrics.skippedScopeEntries += 1
                    continue
                }
                guard !mountedChildNames.contains(name) else {
                    metrics.skippedVolumeEntries += 1
                    continue
                }
                guard error == 0, has(ATTR_CMN_DEVID), has(ATTR_CMN_OBJTYPE), has(ATTR_CMN_FILEID) else {
                    if error == UInt32(EDEADLK) { metrics.skippedCloudDirectories += 1 } else { metrics.failures += 1 }
                    continue
                }
                let device = next(dev_t.self)
                let isDirectory = next(fsobj_type_t.self) == VDIR.rawValue
                let modified = has(ATTR_CMN_MODTIME) ? next(timespec.self) : timespec()
                var hasBundleBit = false
                if has(ATTR_CMN_FNDRINFO) {
                    // Finder flags are big-endian, after the eight bytes of window bounds.
                    hasBundleBit = UInt16(bigEndian: (field + 8).loadUnaligned(as: UInt16.self)) & 0x2000 != 0
                    field += 32
                }
                let isDataless = has(ATTR_CMN_FLAGS) && next(UInt32.self) & UInt32(SF_DATALESS) != 0
                let inode = next(UInt64.self)

                if restrictToVolume && !allowedVolumeDevices.contains(device) {
                    metrics.skippedVolumeEntries += 1
                    continue
                }

                let bytes: UInt64
                if isDirectory {
                    bytes = 0
                    metrics.directories += 1
                    if isDataless {
                        metrics.skippedCloudDirectories += 1
                        if !showsChildRows { continue }
                    }
                } else {
                    bytes = returned.fileattr & attrgroup_t(sizeAttribute) != 0 ? UInt64(max(0, next(off_t.self))) : 0
                    metrics.files += 1
                    if !showsChildRows {
                        let (sum, overflow) = hiddenFileBytes.addingReportingOverflow(bytes)
                        hiddenFileBytes = overflow ? .max : sum
                        continue
                    }
                }

                let path = childPathPrefix + name
                let isPackage: Bool
                // A folder is a package through its extension or its bundle bit, so one with
                // neither skips the per-folder lookup.
                if showsChildRows && isDirectory && !isDataless && (hasBundleBit || name.dropFirst().contains(".")) {
                    let childURL = URL(fileURLWithPath: openedPath == parent.path ? path : openedPathPrefix + name,
                                       isDirectory: true)
                    isPackage = (try? childURL.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
                } else {
                    isPackage = false
                }

                entries.append(UsageEntry(
                    path: path,
                    name: name,
                    isDirectory: isDirectory,
                    isPackage: isPackage,
                    canInspect: showsChildRows && isDirectory && !isDataless && (!isPackage || showPackageContents),
                    canMeasure: isDirectory && !isDataless,
                    isDataless: isDataless,
                    bytes: bytes,
                    modificationDate: Date(timeIntervalSince1970: TimeInterval(modified.tv_sec) + TimeInterval(modified.tv_nsec) / 1_000_000_000),
                    device: device,
                    inode: ino_t(inode)
                ))
            }
        }

        return UsageChunk(entries: entries, hiddenFileBytes: hiddenFileBytes, metrics: metrics, isFinished: finished)
    }

    private func finish() {
        if let descriptor { Darwin.close(descriptor) }
        descriptor = nil
        finished = true
    }
}

private let Darwin512ByteBlocks = 512

/// Reads the kernel's cached mount table without asking mounted filesystems for
/// fresh status. Known child mounts can then be skipped before per-entry metadata.
struct UsageMountTable {
    struct Mount {
        let path: String
        let type: String
        let isLocal: Bool
        var device = ""
        var usedBytes: UInt64 = 0

        var supportsLocalScan: Bool {
            isLocal && ["apfs", "hfs", "exfat", "msdos", "ntfs", "udf", "cd9660"].contains(type)
        }
    }

    let mounts: [Mount]

    static func current() throws -> UsageMountTable {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { throw UsageWalkerError.cannotReadLocalStorage }
        defer { free(buffer) }
        return UsageMountTable(mounts: (0..<Int(count)).map { index in
            let info = buffer[index]
            return Mount(
                path: withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) },
                type: withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) },
                isLocal: info.f_flags & UInt32(MNT_LOCAL) != 0,
                device: withUnsafeBytes(of: info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) },
                usedBytes: (info.f_blocks - min(info.f_blocks, info.f_bfree)) * UInt64(info.f_bsize)
            )
        })
    }

    func allowsScan(at path: String) -> Bool {
        mounts.filter { Self.contains(path, in: $0.path) }
            .max { $0.path.count < $1.path.count }?.supportsLocalScan ?? false
    }

    /// Validate each component before accessing the next. Resolving all symlinks
    /// in one call would let an intermediate alias reach a known remote mount
    /// before the mounted filesystem can be checked.
    func checkedRootPath(_ url: URL) throws -> String {
        var components = url.path.split(separator: "/").reversed().map(String.init)
        var path = "/"
        var links = 0
        while let component = components.popLast() {
            if component == "." { continue }
            if component == ".." {
                path = (path as NSString).deletingLastPathComponent
                continue
            }
            let next = (path as NSString).appendingPathComponent(component)
            let nextURL = URL(fileURLWithPath: next, isDirectory: true)
            guard allowsScan(at: next) else { throw UsageWalkerError.unsupportedVolume(nextURL) }
            var info = stat()
            guard lstat(next, &info) == 0 else { throw UsageWalkerError.cannotOpen(nextURL, errno) }
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK && !components.isEmpty {
                links += 1
                guard links <= Int(MAXSYMLINKS) else { throw UsageWalkerError.cannotOpen(nextURL, ELOOP) }
                var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
                let length = bytes.withUnsafeMutableBytes { buffer in
                    readlink(next, buffer.baseAddress!.assumingMemoryBound(to: CChar.self), buffer.count)
                }
                guard length >= 0 else { throw UsageWalkerError.cannotOpen(nextURL, errno) }
                guard length < bytes.count, let target = String(bytes: bytes.prefix(length), encoding: .utf8) else {
                    throw UsageWalkerError.cannotOpen(nextURL, ENAMETOOLONG)
                }
                if target.hasPrefix("/") { path = "/" }
                components.append(contentsOf: target.split(separator: "/").reversed().map(String.init))
                continue
            }
            if type != S_IFDIR { throw UsageWalkerError.notDirectory(nextURL) }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { throw UsageWalkerError.cloudFolder(nextURL) }
            path = next
        }
        return path
    }

    /// Space used by the startup disk's other mounted APFS volumes (swap, boot files,
    /// pending updates). They share its capacity, and a scan of "/" does not enter them.
    func bytesOnUnscannedStartupVolumes() -> UInt64 {
        func container(_ device: String) -> Substring? {
            // "/dev/disk3s1s1" and "/dev/disk3s6" both belong to container "disk3".
            guard device.hasPrefix("/dev/disk"),
                  let slice = device.dropFirst("/dev/disk".count).firstIndex(of: "s") else { return nil }
            return device[..<slice]
        }
        guard let startup = mounts.first(where: { $0.path == "/" }).flatMap({ container($0.device) }) else { return 0 }
        let scanned: Set<String> = ["/", "/System/Volumes/Data"]
        return mounts.filter { !scanned.contains($0.path) && $0.type == "apfs" && container($0.device) == startup }
            .reduce(0) { $0 + $1.usedBytes }
    }

    func childrenToSkip(under root: String, restrictToVolume: Bool) -> [String: Set<String>] {
        var children: [String: Set<String>] = [:]
        for mount in mounts where mount.path != root && Self.contains(mount.path, in: root) {
            if restrictToVolume || !mount.supportsLocalScan {
                let path = mount.path as NSString
                children[path.deletingLastPathComponent, default: []].insert(path.lastPathComponent)
            }
        }
        return children
    }

    private static func contains(_ path: String, in parent: String) -> Bool {
        path == parent || path.hasPrefix(parent == "/" ? "/" : parent + "/")
    }
}
