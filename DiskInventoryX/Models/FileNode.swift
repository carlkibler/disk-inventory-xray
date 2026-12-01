//
//  FileNode.swift
//  DiskInventoryX
//
//  File system node representing a file or folder
//

import Foundation
import AppKit
import UniformTypeIdentifiers

enum FileNodeType: Equatable {
    case regular
    case otherSpace
    case unscannedSpace
    case systemVolumes
    case freeSpace
    case summary
    case incompleteSummary
}

class FileNode: Identifiable {
    /// Object identity is unique for the lifetime of a node and avoids allocating
    /// and storing a UUID for every item in a scan.
    var id: ObjectIdentifier { ObjectIdentifier(self) }
    let url: URL
    let name: String
    let isDirectory: Bool
    let isPackage: Bool
    var size: UInt64
    let type: FileNodeType
    /// True when the folder's size is known but its contents were deliberately not retained.
    var isSummarized = false
    /// The displayed size includes only the entries measured so far.
    var isSizePending = false
    var isSizeIncomplete = false
    /// macOS did not allow this folder to be listed.
    var isUnreadable = false
    /// Scanning was stopped before this folder was measured. Opening it measures it.
    var wasMeasurementStopped = false
    var isScanExcluded = false
    var canInspectContents = false
    var hasLoadedContents = false
    var measuredEntry: UsageEntry?

    weak var parent: FileNode?
    var children: [FileNode] = []

    /// A plain description for a folder whose real name says little about what it holds.
    private(set) lazy var friendlyName: String? = type == .regular && isDirectory
        ? Self.friendlyName(forPath: url.path, home: FileManager.default.homeDirectoryForCurrentUser.path)
        : nil

    var displayName: String { friendlyName ?? name }

    // Lazily computed properties
    private var _kindName: String?
    private var _icon: NSImage?

    // MARK: - Initialization

    init(url: URL, name: String? = nil, isDirectory: Bool = false, isPackage: Bool = false,
         size: UInt64 = 0, type: FileNodeType = .regular) {
        self.url = url
        self.name = name ?? url.lastPathComponent
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.size = size
        self.type = type
    }

    // MARK: - Computed Properties

    var kindName: String {
        if let cached = _kindName {
            return cached
        }

        switch type {
        case .otherSpace:
            _kindName = "Other Space"
        case .unscannedSpace:
            _kindName = "Not Scanned"
        case .systemVolumes:
            _kindName = "macOS Volumes"
        case .freeSpace:
            _kindName = "Free Space"
        case .summary:
            _kindName = "Summarized Items"
        case .incompleteSummary:
            _kindName = "Incomplete Scan"
        case .regular:
            if isDirectory && !isPackage {
                _kindName = isSummarized ? "Summarized Folder" : "Folder"
            } else if let utType, utType != .data, let description = utType.localizedDescription {
                _kindName = description
            } else {
                // Finder's name for a file whose type macOS does not recognize.
                _kindName = "Document"
            }
        }

        return _kindName ?? "Unknown"
    }

    var utType: UTType? {
        guard type == .regular else { return nil }
        if isDirectory && !isPackage {
            return .folder
        }
        return UTType(filenameExtension: url.pathExtension) ?? .data
    }

    var icon: NSImage {
        if let cached = _icon {
            return cached
        }

        switch type {
        case .freeSpace:
            _icon = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: "Free Space")
                ?? NSImage(named: NSImage.folderName)!
        case .otherSpace:
            _icon = NSImage(systemSymbolName: "questionmark.folder", accessibilityDescription: "Other Space")
                ?? NSImage(named: NSImage.folderName)!
        case .unscannedSpace:
            _icon = NSImage(systemSymbolName: "lock.rectangle.stack", accessibilityDescription: "Not Scanned")
                ?? NSImage(named: NSImage.folderName)!
        case .systemVolumes:
            _icon = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "macOS Volumes")
                ?? NSImage(named: NSImage.folderName)!
        case .summary:
            _icon = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Summarized Items")
                ?? NSImage(named: NSImage.folderName)!
        case .incompleteSummary:
            _icon = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Incomplete Scan")
                ?? NSImage(named: NSImage.folderName)!
        case .regular:
            _icon = NSWorkspace.shared.icon(forFile: url.path)
        }

        _icon?.size = NSSize(width: 16, height: 16)
        return _icon ?? NSImage(named: NSImage.folderName)!
    }

    var displayPath: String {
        var components: [String] = []
        var current: FileNode? = self

        while let node = current {
            components.insert(node.name, at: 0)
            current = node.parent
        }

        return components.joined(separator: "/")
    }

    var isSpecialItem: Bool {
        type != .regular
    }

    func containsNode(where predicate: (FileNode) -> Bool) -> Bool {
        predicate(self) || children.contains { $0.containsNode(where: predicate) }
    }

    // MARK: - Friendly names

    private static let friendlyHomeFolders = [
        ".Trash": "Trash",
        "Library/Mobile Documents": "iCloud files synced to this Mac",
        "Library/Mobile Documents/com~apple~CloudDocs": "iCloud Drive",
        "Library/CloudStorage": "Cloud storage synced to this Mac",
        "Library/Application Support": "App data",
        "Library/Caches": "App caches",
        "Library/Containers": "Sandboxed app data",
        "Library/Group Containers": "Data shared between apps",
        "Library/Developer/CoreSimulator": "iOS Simulator devices",
        "Library/Developer/Xcode/DerivedData": "Xcode build products",
    ]

    static func friendlyName(forPath path: String, home: String) -> String? {
        guard path.hasPrefix(home + "/") else { return nil }
        let relative = String(path.dropFirst(home.count + 1))
        if let known = friendlyHomeFolders[relative] { return known }

        let folder = (relative as NSString).deletingLastPathComponent
        let name = (relative as NSString).lastPathComponent
        if folder == "Library/CloudStorage" {
            // "GoogleDrive-name@example.com" is a provider and the account it syncs.
            let parts = name.split(separator: "-", maxSplits: 1).map(String.init)
            let provider = parts[0] == "GoogleDrive" ? "Google Drive" : parts[0]
            return parts.count == 2 ? "\(provider) (\(parts[1]))" : provider
        }
        if folder == "Library/Mobile Documents", let app = name.split(separator: "~").last, app != name {
            // "iCloud~md~obsidian" and "com~apple~Pages" are one app's iCloud documents.
            return "\(app) (iCloud)"
        }
        return nil
    }

    // MARK: - Tree Operations

    func findNode(at path: [String]) -> FileNode? {
        guard !path.isEmpty else { return self }

        let targetName = path[0]
        guard let child = children.first(where: { $0.name == targetName }) else {
            return nil
        }

        if path.count == 1 {
            return child
        }

        return child.findNode(at: Array(path.dropFirst()))
    }

    func pathFromRoot() -> [FileNode] {
        var path: [FileNode] = [self]
        var current = parent

        while let node = current {
            path.insert(node, at: 0)
            current = node.parent
        }

        return path
    }

    func sortChildrenBySize() {
        children.sort { $0.size > $1.size }
        for child in children where child.isDirectory {
            child.sortChildrenBySize()
        }
    }

    func recalculateSize() {
        if isDirectory {
            size = children.reduce(0) { $0 + $1.size }
        }
    }
}

// MARK: - Hashable

extension FileNode: Hashable {
    static func == (lhs: FileNode, rhs: FileNode) -> Bool {
        lhs === rhs
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

// MARK: - CustomStringConvertible

extension FileNode: CustomStringConvertible {
    var description: String {
        "\(name) (\(FileSizeFormatter.string(from: size)))"
    }
}
