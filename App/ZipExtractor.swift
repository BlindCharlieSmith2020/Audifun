import Foundation
import Compression

/// Safe, STREAMING ZIP extractor using Apple's Compression framework
/// (COMPRESSION_ZLIB is raw DEFLATE, RFC 1951 — exactly what zip entries
/// store). No third-party code. The archive and each entry are processed
/// in chunks, so multi-GB archives never load into memory (the old
/// whole-file version could be killed silently on large archives).
/// Per-entry failures are collected in `skipped` with reasons and never
/// abort the whole extraction. Supports stored + deflated entries,
/// ZIP64, CRC-32 verification. Not supported, honestly: encrypted
/// entries, other compression methods (bzip2/lzma), multi-disk
/// archives, .rar/.7z (different formats).
enum ZipError: LocalizedError {
    case notAZip, corrupt(String), unsupported(String), unsafe(String), tooLarge, cancelled
    var errorDescription: String? {
        switch self {
        case .notAZip: return "Not a zip archive"
        case .corrupt(let m): return "Corrupt zip: \(m)"
        case .unsupported(let m): return "Unsupported zip feature: \(m)"
        case .unsafe(let m): return "Refused unsafe zip entry: \(m)"
        case .tooLarge: return "Archive is too large to extract safely"
        case .cancelled: return "Extraction cancelled"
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

    /// progress: (entries done, entries total, current entry name)
    static func extract(zipURL: URL, to destination: URL,
                        progress: ((Int, Int, String) -> Void)? = nil,
                        cancelled: (() -> Bool)? = nil) throws -> ZipExtractResult {
        let handle = try FileHandle(forReadingFrom: zipURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        let entries = try readCentralDirectory(handle: handle, fileSize: fileSize)
        guard entries.count <= ZipSafety.maxEntries else { throw ZipError.tooLarge }
        let total = entries.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
        guard total <= ZipSafety.maxTotalBytes else { throw ZipError.tooLarge }

        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let destPath = destination.standardizedFileURL.path
        var result = ZipExtractResult()
        let fileEntries = entries.filter { !ZipSafety.isDirectoryEntry($0.name) }

        for (index, entry) in fileEntries.enumerated() {
            if cancelled?() == true { throw ZipError.cancelled }
            progress?(index, fileEntries.count, entry.name)
            guard let parts = ZipSafety.safeComponents(for: entry.name) else {
                result.skipped.append("\(entry.name) (unsafe path refused)"); continue
            }
            if ZipSafety.isSymlink(externalAttributes: entry.externalAttributes) {
                result.skipped.append("\(entry.name) (symlink refused)"); continue
            }
            if entry.flags & 0x1 != 0 {
                result.skipped.append("\(entry.name) (encrypted)"); continue
            }
            guard ZipSafety.withinLimits(entryCount: entries.count, totalBytes: total,
                                         entryBytes: entry.uncompressedSize,
                                         compressedBytes: entry.compressedSize) else {
                result.skipped.append("\(entry.name) (too large)"); continue
            }
            var out = destination
            for part in parts { out.appendPathComponent(part) }
            guard out.standardizedFileURL.path.hasPrefix(destPath + "/") else {
                result.skipped.append("\(entry.name) (unsafe path refused)"); continue
            }
            do {
                try fm.createDirectory(at: out.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                out = uniqueURL(out)
                try extractEntry(handle: handle, entry: entry, to: out, cancelled: cancelled)
                result.extracted.append(out)
            } catch ZipError.cancelled {
                try? fm.removeItem(at: out)
                throw ZipError.cancelled
            } catch {
                try? fm.removeItem(at: out)
                result.skipped.append("\(entry.name) (\(error.localizedDescription))")
            }
        }
        progress?(fileEntries.count, fileEntries.count, "")
        return result
    }

    /// Streams one entry to disk in chunks, verifying size and CRC.
    private static func extractEntry(handle: FileHandle, entry: Entry, to out: URL,
                                     cancelled: (() -> Bool)?) throws {
        let fm = FileManager.default
        try handle.seek(toOffset: entry.localHeaderOffset)
        let header = try readExact(handle, 30)
        guard header.count == 30, u32(header, 0) == 0x0403_4B50 else {
            throw ZipError.corrupt("bad local header for \(entry.name)")
        }
        let nameLen = Int(u16(header, 26))
        let extraLen = Int(u16(header, 28))
        try handle.seek(toOffset: entry.localHeaderOffset + 30 + UInt64(nameLen + extraLen))

        guard fm.createFile(atPath: out.path, contents: nil) else {
            throw ZipError.corrupt("could not create \(out.lastPathComponent)")
        }
        let writer = try FileHandle(forWritingTo: out)
        defer { try? writer.close() }

        var crcState: UInt32 = 0xFFFF_FFFF
        var written: UInt64 = 0
        func emit(_ chunk: Data) throws {
            crcState = zipCRC32Update(crcState, chunk)
            written += UInt64(chunk.count)
            try writer.write(contentsOf: chunk)
        }

        var remaining = entry.compressedSize
        switch entry.method {
        case 0: // stored
            while remaining > 0 {
                if cancelled?() == true { throw ZipError.cancelled }
                let chunk = try readExact(handle, Int(min(remaining, 1 << 20)))
                if chunk.isEmpty { throw ZipError.corrupt("truncated data for \(entry.name)") }
                remaining -= UInt64(chunk.count)
                try emit(chunk)
            }
        case 8: // deflate, streamed through Compression
            var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
                                            dst_size: 0,
                                            src_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
                                            src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw ZipError.corrupt("inflate init failed for \(entry.name)")
            }
            defer { compression_stream_destroy(&stream) }
            let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 18)
            defer { outBuffer.deallocate() }
            var input = Data()
            var inputOffset = 0
            var finished = false
            while !finished {
                if cancelled?() == true { throw ZipError.cancelled }
                if inputOffset >= input.count, remaining > 0 {
                    input = try readExact(handle, Int(min(remaining, 1 << 20)))
                    if input.isEmpty { throw ZipError.corrupt("truncated data for \(entry.name)") }
                    remaining -= UInt64(input.count)
                    inputOffset = 0
                }
                let isLast = remaining == 0
                let status: compression_status = input.withUnsafeBytes { raw in
                    let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    stream.src_ptr = UnsafeMutablePointer(mutating: base?.advanced(by: inputOffset)
                        ?? UnsafePointer<UInt8>(bitPattern: 1)!)
                    stream.src_size = input.count - inputOffset
                    stream.dst_ptr = outBuffer
                    stream.dst_size = 1 << 18
                    let flags = isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    return compression_stream_process(&stream, flags)
                }
                inputOffset = input.count - stream.src_size
                let produced = (1 << 18) - stream.dst_size
                if produced > 0 {
                    try emit(Data(bytes: outBuffer, count: produced))
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    if isLast && produced == 0 && inputOffset >= input.count {
                        throw ZipError.corrupt("inflate stalled for \(entry.name)")
                    }
                case COMPRESSION_STATUS_END:
                    finished = true
                default:
                    throw ZipError.corrupt("inflate failed for \(entry.name)")
                }
            }
        default:
            throw ZipError.unsupported("compression method \(entry.method) for \(entry.name)")
        }

        guard written == entry.uncompressedSize else {
            throw ZipError.corrupt("size mismatch for \(entry.name): wrote \(written), expected \(entry.uncompressedSize)")
        }
        guard (crcState ^ 0xFFFF_FFFF) == entry.crc else {
            throw ZipError.corrupt("CRC mismatch for \(entry.name)")
        }
    }

    private static func readExact(_ handle: FileHandle, _ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        return data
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

    // MARK: - Parsing (central directory read from file tail)

    private static func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
    private static func u64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(u32(d, o)) | (UInt64(u32(d, o + 4)) << 32)
    }

    private static func readCentralDirectory(handle: FileHandle, fileSize: UInt64) throws -> [Entry] {
        guard fileSize >= 22 else { throw ZipError.notAZip }
        let tailCount = Int(min(fileSize, 65_557))
        try handle.seek(toOffset: fileSize - UInt64(tailCount))
        let tail = try readExact(handle, tailCount)
        let sig: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        var eocd: Int? = nil
        var i = tail.count - 22
        while i >= 0 {
            if Array(tail[i..<(i + 4)]) == sig { eocd = i; break }
            i -= 1
        }
        guard let e = eocd else { throw ZipError.notAZip }
        var count = Int(u16(tail, e + 10))
        var cdSize = UInt64(u32(tail, e + 12))
        var cdOffset = UInt64(u32(tail, e + 16))
        if count == 0xFFFF || cdOffset == 0xFFFF_FFFF || cdSize == 0xFFFF_FFFF {
            let locSig: [UInt8] = [0x50, 0x4B, 0x06, 0x07]
            guard e >= 20, Array(tail[(e - 20)..<(e - 16)]) == locSig else {
                throw ZipError.corrupt("missing ZIP64 locator")
            }
            let recOffset = u64(tail, e - 20 + 8)
            try handle.seek(toOffset: recOffset)
            let rec = try readExact(handle, 56)
            guard rec.count == 56, u32(rec, 0) == 0x0606_4B50 else {
                throw ZipError.corrupt("bad ZIP64 record")
            }
            count = Int(u64(rec, 32))
            cdSize = u64(rec, 40)
            cdOffset = u64(rec, 48)
        }
        guard count <= ZipSafety.maxEntries else { throw ZipError.tooLarge }
        try handle.seek(toOffset: cdOffset)
        let data = try readExact(handle, Int(cdSize))
        guard data.count == Int(cdSize) else { throw ZipError.corrupt("truncated central directory") }

        var entries: [Entry] = []
        var o = 0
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
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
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
}
