import Foundation
import Compression

/// Minimal, safe ZIP extractor using Apple's Compression framework
/// (COMPRESSION_ZLIB is raw DEFLATE, RFC 1951 — exactly what zip entries
/// store). No third-party code. Supports stored + deflated entries,
/// ZIP64 sizes/offsets in extra fields, CRC-32 verification.
/// Not supported, honestly: encrypted entries, other compression methods
/// (bzip2/lzma), multi-disk archives, .rar/.7z (different formats).
enum ZipError: LocalizedError {
    case notAZip, corrupt(String), unsupported(String), unsafe(String), tooLarge
    var errorDescription: String? {
        switch self {
        case .notAZip: return "Not a zip archive"
        case .corrupt(let m): return "Corrupt zip: \(m)"
        case .unsupported(let m): return "Unsupported zip feature: \(m)"
        case .unsafe(let m): return "Refused unsafe zip entry: \(m)"
        case .tooLarge: return "Archive is too large to extract safely"
        }
    }
}

struct ZipExtractResult {
    var extracted: [URL] = []
    var skipped: [String] = []
}

enum ZipExtractor {
    private struct Entry {
        var name: String
        var method: UInt16
        var flags: UInt16
        var crc: UInt32
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var localHeaderOffset: UInt64
        var externalAttributes: UInt32
    }

    /// Extracts `zipURL` under `destination` (created if needed), preserving
    /// folder structure. Existing files are never overwritten: collisions
    /// get " (2)", " (3)", … like the batch converter.
    static func extract(zipURL: URL, to destination: URL,
                        progress: ((String) -> Void)? = nil) throws -> ZipExtractResult {
        let data = try Data(contentsOf: zipURL)
        let entries = try readCentralDirectory(data)
        guard entries.count <= ZipSafety.maxEntries else { throw ZipError.tooLarge }
        let total = entries.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
        guard total <= ZipSafety.maxTotalBytes else { throw ZipError.tooLarge }

        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let destPath = destination.standardizedFileURL.path
        var result = ZipExtractResult()

        for entry in entries {
            if ZipSafety.isDirectoryEntry(entry.name) { continue }
            guard let parts = ZipSafety.safeComponents(for: entry.name) else {
                result.skipped.append(entry.name); continue
            }
            if ZipSafety.isSymlink(externalAttributes: entry.externalAttributes) {
                result.skipped.append(entry.name + " (symlink refused)"); continue
            }
            if entry.flags & 0x1 != 0 {
                result.skipped.append(entry.name + " (encrypted)"); continue
            }
            guard ZipSafety.withinLimits(entryCount: entries.count, totalBytes: total,
                                         entryBytes: entry.uncompressedSize,
                                         compressedBytes: entry.compressedSize) else {
                result.skipped.append(entry.name + " (too large)"); continue
            }
            var out = destination
            for part in parts { out.appendPathComponent(part) }
            // Belt and braces: the final path must stay inside destination.
            guard out.standardizedFileURL.path.hasPrefix(destPath + "/") else {
                result.skipped.append(entry.name); continue
            }
            progress?(parts.last ?? entry.name)
            let payload = try entryData(data, entry)
            guard zipCRC32(payload) == entry.crc else {
                throw ZipError.corrupt("CRC mismatch for \(entry.name)")
            }
            try fm.createDirectory(at: out.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            out = uniqueURL(out)
            try payload.write(to: out, options: .atomic)
            result.extracted.append(out)
        }
        return result
    }

    private static func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    // MARK: - Parsing

    private static func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
    private static func u64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(u32(d, o)) | (UInt64(u32(d, o + 4)) << 32)
    }

    private static func readCentralDirectory(_ data: Data) throws -> [Entry] {
        // Find End Of Central Directory record (scan last 64 KB + comment).
        let sig: [UInt8] = [0x50, 0x4B, 0x05, 0x06] // PK\x05\x06
        let scanStart = max(0, data.count - 65_557)
        var eocd: Int? = nil
        if data.count >= 22 {
            var i = data.count - 22
            while i >= scanStart {
                if Array(data[i..<(i + 4)]) == sig { eocd = i; break }
                i -= 1
            }
        }
        guard let e = eocd else { throw ZipError.notAZip }
        var count = Int(u16(data, e + 10))
        var cdOffset = UInt64(u32(data, e + 16))
        // ZIP64 end-of-central-directory locator/record, if present.
        if count == 0xFFFF || cdOffset == 0xFFFF_FFFF {
            let locSig: [UInt8] = [0x50, 0x4B, 0x06, 0x07]
            guard e >= 20, Array(data[(e - 20)..<(e - 16)]) == locSig else {
                throw ZipError.corrupt("missing ZIP64 locator")
            }
            let recOffset = Int(u64(data, e - 20 + 8))
            guard recOffset + 56 <= data.count, u32(data, recOffset) == 0x0606_4B50 else {
                throw ZipError.corrupt("bad ZIP64 record")
            }
            count = Int(u64(data, recOffset + 32))
            cdOffset = u64(data, recOffset + 48)
        }
        guard count <= ZipSafety.maxEntries else { throw ZipError.tooLarge }

        var entries: [Entry] = []
        var o = Int(cdOffset)
        for _ in 0..<count {
            guard o + 46 <= data.count, u32(data, o) == 0x0201_4B50 else {
                throw ZipError.corrupt("bad central directory entry")
            }
            let flags = u16(data, o + 8)
            let method = u16(data, o + 10)
            let crc = u32(data, o + 16)
            var comp = UInt64(u32(data, o + 20))
            var uncomp = UInt64(u32(data, o + 24))
            let nameLen = Int(u16(data, o + 28))
            let extraLen = Int(u16(data, o + 30))
            let commentLen = Int(u16(data, o + 32))
            let extAttrs = u32(data, o + 38)
            var localOffset = UInt64(u32(data, o + 42))
            guard o + 46 + nameLen + extraLen + commentLen <= data.count else {
                throw ZipError.corrupt("truncated central directory")
            }
            let nameData = data[(o + 46)..<(o + 46 + nameLen)]
            // Bit 11 of flags = UTF-8 names; otherwise assume CP437-ish ASCII.
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            // ZIP64 extra field (0x0001): values in order uncomp, comp, offset.
            var x = o + 46 + nameLen
            let xEnd = x + extraLen
            while x + 4 <= xEnd {
                let tag = u16(data, x), size = Int(u16(data, x + 2))
                if tag == 0x0001 {
                    var p = x + 4
                    if uncomp == 0xFFFF_FFFF { uncomp = u64(data, p); p += 8 }
                    if comp == 0xFFFF_FFFF { comp = u64(data, p); p += 8 }
                    if localOffset == 0xFFFF_FFFF { localOffset = u64(data, p) }
                }
                x += 4 + size
            }
            entries.append(Entry(name: name, method: method, flags: flags, crc: crc,
                                 compressedSize: comp, uncompressedSize: uncomp,
                                 localHeaderOffset: localOffset, externalAttributes: extAttrs))
            o += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func entryData(_ data: Data, _ entry: Entry) throws -> Data {
        let o = Int(entry.localHeaderOffset)
        guard o + 30 <= data.count, u32(data, o) == 0x0403_4B50 else {
            throw ZipError.corrupt("bad local header for \(entry.name)")
        }
        let nameLen = Int(u16(data, o + 26))
        let extraLen = Int(u16(data, o + 28))
        let start = o + 30 + nameLen + extraLen
        let end = start + Int(entry.compressedSize)
        guard start >= 0, end <= data.count else {
            throw ZipError.corrupt("truncated data for \(entry.name)")
        }
        let raw = data[start..<end]
        switch entry.method {
        case 0: // stored
            return Data(raw)
        case 8: // deflate
            return try inflate(Data(raw), expectedSize: Int(entry.uncompressedSize))
        default:
            throw ZipError.unsupported("compression method \(entry.method) for \(entry.name)")
        }
    }

    private static func inflate(_ raw: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        var out = Data(count: expectedSize)
        let written: Int = out.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self), expectedSize,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self), raw.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { throw ZipError.corrupt("inflate failed") }
        return out
    }
}
