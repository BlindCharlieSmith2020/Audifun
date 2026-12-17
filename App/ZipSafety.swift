import Foundation

/// Pure, host-testable safety rules for archive extraction.
/// A zip entry is only ever written under the chosen destination folder:
/// absolute paths, ".." traversal, Windows drive paths, backslash tricks,
/// empty names and NUL bytes are all refused.
enum ZipSafety {
    static let maxEntries = 50000
    static let maxTotalBytes: UInt64 = 16_000_000_000     // 16 GB extracted (disk checked separately)
    static let maxEntryBytes: UInt64 = 4_000_000_000      // 4 GB per file
    static let maxRatio: Double = 200                     // zip-bomb guard

    /// Returns cleaned relative path components, or nil if unsafe.
    static func safeComponents(for entryName: String) -> [String]? {
        if entryName.contains("\0") { return nil }
        let normalised = entryName.replacingOccurrences(of: "\\", with: "/")
        if normalised.hasPrefix("/") { return nil }
        // Windows drive / UNC style: "C:/..." or "//server/..."
        if normalised.count >= 2 {
            let chars = Array(normalised)
            if chars[1] == ":" { return nil }
        }
        var parts: [String] = []
        for raw in normalised.split(separator: "/", omittingEmptySubsequences: true) {
            let part = String(raw)
            if part == "." { continue }
            if part == ".." { return nil }
            if part.isEmpty { continue }
            parts.append(part)
        }
        return parts.isEmpty ? nil : parts
    }

    static func isDirectoryEntry(_ entryName: String) -> Bool {
        entryName.hasSuffix("/") || entryName.hasSuffix("\\")
    }

    /// Unix symlink entries carry file type 0o120000 in the high external
    /// attributes. We never create symlinks from archives.
    static func isSymlink(externalAttributes: UInt32) -> Bool {
        ((externalAttributes >> 16) & 0o170000) == 0o120000
    }

    static func withinLimits(entryCount: Int, totalBytes: UInt64,
                             entryBytes: UInt64, compressedBytes: UInt64) -> Bool {
        if entryCount > maxEntries { return false }
        if totalBytes > maxTotalBytes { return false }
        if entryBytes > maxEntryBytes { return false }
        if compressedBytes > 0, entryBytes > 1_000_000,
           Double(entryBytes) / Double(compressedBytes) > maxRatio { return false }
        return true
    }
}

/// CRC-32 (IEEE) as stored in zip central directories.
/// Incremental form for streaming extraction: start state 0xFFFFFFFF,
/// feed chunks, final value is state ^ 0xFFFFFFFF.
private let zipCRC32Table: [UInt32] = (0..<256).map { i in
    var c = UInt32(i)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    return c
}

func zipCRC32Update(_ state: UInt32, _ data: Data) -> UInt32 {
    var crc = state
    for byte in data {
        crc = zipCRC32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc
}

func zipCRC32(_ data: Data) -> UInt32 {
    zipCRC32Update(0xFFFF_FFFF, data) ^ 0xFFFF_FFFF
}
