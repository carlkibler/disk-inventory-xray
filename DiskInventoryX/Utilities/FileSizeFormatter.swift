//
//  FileSizeFormatter.swift
//  DiskInventoryX
//
//  Human-readable file size formatting
//

import Foundation

enum FileSizeFormatter {
    private static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
        return formatter
    }()

    static func string(from bytes: UInt64) -> String {
        byteCountFormatter.string(fromByteCount: Int64(bytes))
    }

    static func string(from bytes: Int64) -> String {
        byteCountFormatter.string(fromByteCount: bytes)
    }

    static func summaryString(from bytes: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        var value = Double(bytes)
        var index = 0
        // Promote before rounding would briefly show 1,000.0 in the smaller unit.
        while value >= 999.95 && index < units.count - 1 {
            value /= 1_000
            index += 1
        }
        return "\(value.formatted(.number.precision(.fractionLength(1)))) \(units[index])"
    }

    /// Returns a shorter format for compact display
    static func shortString(from bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: Int64(bytes))
    }
}
