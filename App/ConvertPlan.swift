import Foundation

/// Pure batch-conversion planning (Foundation only, host-testable).
/// Honest format support: inputs wav/mp3/m4a/aac/flac/aiff/caf (AVFoundation),
/// ogg (stb_vorbis decode), mid (rendered through Charlie's SF2).
/// Outputs: WAV (PCM 16-bit) and M4A (AAC) only. MP3 encoding has no Apple
/// encoder (LAME is LGPL, not bundled), FLAC encoding is not reliably
/// available via AVAudioFile, and OGG encoding would need libvorbis
/// (stb_vorbis is decode-only) — none of those are promised.
enum ConvertFormat: String, CaseIterable, Identifiable {
    case wav, m4a
    var id: String { rawValue }
    var fileExtension: String { rawValue }
    var label: String { self == .wav ? "WAV" : "M4A (AAC)" }
}

struct ConvertOptions {
    var format: ConvertFormat = .m4a
    /// 0 = keep original sample rate (MIDI renders at 44100).
    var sampleRate: Int = 0
    var bitrateKbps: Int = 192
    var skipExisting: Bool = true
}

struct ConvertJob {
    let input: URL
    let output: URL
    /// Non-nil when the job will not run (e.g. output exists and skip is on).
    let skipReason: String?
}

let convertibleExtensions: Set<String> = [
    "wav", "mp3", "m4a", "aac", "flac", "aiff", "aif", "caf", "ogg", "oga", "mid", "midi",
]

func isConvertible(_ url: URL) -> Bool {
    convertibleExtensions.contains(url.pathExtension.lowercased())
}

/// Recursively collect convertible files under a folder, sorted by path.
func scanForConvertible(folder: URL) -> [URL] {
    let fm = FileManager.default
    guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                     options: [.skipsHiddenFiles]) else { return [] }
    var found: [URL] = []
    for case let url as URL in walker {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if !isDir && isConvertible(url) { found.append(url) }
    }
    return found.sorted { $0.path.lowercased() < $1.path.lowercased() }
}

/// Plan a batch: keep base names, change extension, land in outputDir.
/// Existing outputs are skipped when options.skipExisting, otherwise
/// overwritten. Name collisions inside the batch get " (2)", " (3)", …
func planConversion(inputs: [URL], outputDir: URL, options: ConvertOptions,
                    existingOutputs: Set<String>) -> [ConvertJob] {
    var used: Set<String> = []
    return inputs.map { input in
        let base = input.deletingPathExtension().lastPathComponent
        var name = "\(base).\(options.format.fileExtension)"
        var counter = 2
        while used.contains(name.lowercased()) {
            name = "\(base) (\(counter)).\(options.format.fileExtension)"
            counter += 1
        }
        used.insert(name.lowercased())
        let output = outputDir.appendingPathComponent(name)
        let exists = existingOutputs.contains(name.lowercased())
        let skip = (exists && options.skipExisting) ? "already exists" : nil
        return ConvertJob(input: input, output: output, skipReason: skip)
    }
}
