import Foundation

// Host tests for ZipSafety + CRC (pure Foundation, no Compression needed).
var failures = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("ok - \(name)") } else { print("FAIL - \(name)"); failures += 1 }
}

check(ZipSafety.safeComponents(for: "Music/song.mp3") == ["Music", "song.mp3"], "normal path")
check(ZipSafety.safeComponents(for: "a/./b.wav") == ["a", "b.wav"], "dot component dropped")
check(ZipSafety.safeComponents(for: "../evil.wav") == nil, "parent traversal refused")
check(ZipSafety.safeComponents(for: "a/../../evil.wav") == nil, "nested traversal refused")
check(ZipSafety.safeComponents(for: "/etc/passwd") == nil, "absolute path refused")
check(ZipSafety.safeComponents(for: "C:\\Windows\\evil.wav") == nil, "windows drive refused")
check(ZipSafety.safeComponents(for: "..\\evil.wav") == nil, "backslash traversal refused")
check(ZipSafety.safeComponents(for: "") == nil, "empty refused")
check(ZipSafety.safeComponents(for: "folder/") == ["folder"], "directory entry")
check(ZipSafety.isDirectoryEntry("folder/"), "isDirectoryEntry slash")
check(ZipSafety.isSymlink(externalAttributes: 0o120777 << 16), "symlink detected")
check(!ZipSafety.isSymlink(externalAttributes: 0o100644 << 16), "regular file not symlink")
check(ZipSafety.withinLimits(entryCount: 10, totalBytes: 1000, entryBytes: 500, compressedBytes: 250), "within limits")
check(!ZipSafety.withinLimits(entryCount: 99999, totalBytes: 0, entryBytes: 0, compressedBytes: 0), "too many entries")
check(!ZipSafety.withinLimits(entryCount: 1, totalBytes: 20_000_000_000, entryBytes: 0, compressedBytes: 0), "total too large")
check(!ZipSafety.withinLimits(entryCount: 1, totalBytes: 100_000_000, entryBytes: 100_000_000, compressedBytes: 1000), "zip bomb ratio refused")
check(zipCRC32(Data("123456789".utf8)) == 0xCBF43926, "CRC32 check value")
check(zipCRC32(Data()) == 0, "CRC32 empty")
check((zipCRC32Update(zipCRC32Update(0xFFFF_FFFF, Data("1234".utf8)), Data("56789".utf8)) ^ 0xFFFF_FFFF) == 0xCBF43926, "CRC32 incremental")

if failures > 0 { print("\(failures) failures"); exit(1) }
print("zip safety tests passed")
