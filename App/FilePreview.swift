import Foundation
import AVFoundation
import SwiftUI
import QuickLook

/// Spoken-friendly file metadata for previews: kind, size, modified date,
/// duration and audio format where AVFoundation can read them.
struct FileMetadata {
    var lines: [String] = []
    var spoken: String { lines.joined(separator: ". ") }
}

enum FilePreview {
    static func metadata(for url: URL) async -> FileMetadata {
        var lines: [String] = [url.lastPathComponent]
        lines.append(kindDescription(url))
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            lines.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        if let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
            lines.append("Modified \(f.string(from: date))")
        }
        switch kind(of: url) {
        case .audio, .midi:
            let asset = AVURLAsset(url: url)
            if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
                lines.append("Duration \(spokenDuration(duration.seconds))")
            }
            if kind(of: url) == .audio,
               let tracks = try? await asset.loadTracks(withMediaType: .audio),
               let track = tracks.first,
               let formats = try? await track.load(.formatDescriptions),
               let desc = formats.first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                lines.append("\(Int(asbd.mSampleRate)) hertz, \(asbd.mChannelsPerFrame) channel\(asbd.mChannelsPerFrame == 1 ? "" : "s")")
            }
        case .ogg:
            lines.append("OGG Vorbis. Duration is shown when playing")
        case .soundfont:
            lines.append("Soundfont. Load it, then play MIDI files through it")
        case .archive:
            lines.append("Zip archive. Extract it into the Imports folder")
        case .other:
            break
        }
        return FileMetadata(lines: lines)
    }

    static func kindDescription(_ url: URL) -> String {
        switch kind(of: url) {
        case .audio: return "\(url.pathExtension.uppercased()) audio file"
        case .ogg: return "OGG Vorbis audio file"
        case .midi: return "MIDI file"
        case .soundfont: return "SF2 soundfont"
        case .archive: return "Zip archive"
        case .other: return "\(url.pathExtension.uppercased()) file"
        }
    }

    static func spokenDuration(_ seconds: Double) -> String {
        let t = Int(seconds.rounded())
        if t < 60 { return "\(t) seconds" }
        return "\(t / 60) minutes \(t % 60) seconds"
    }
}

/// Quick Look sheet (system preview) with a labelled close button.
struct QuickLookSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> QLPreviewController {
        let vc = QLPreviewController()
        vc.dataSource = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: QLPreviewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
