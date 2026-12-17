import Foundation
import AVFoundation
import COgg

enum TrackKind { case audio, ogg, midi, soundfont, archive, other }

func kind(of url: URL) -> TrackKind {
    switch url.pathExtension.lowercased() {
    case "wav", "mp3", "m4a", "aac", "flac", "aiff", "aif", "caf": return .audio
    case "ogg", "oga": return .ogg
    case "mid", "midi": return .midi
    case "sf2", "dls": return .soundfont
    case "zip": return .archive
    default: return .other
    }
}

/// Playback: AVAudioPlayer for wav/mp3/m4a/flac; stb_vorbis-decoded buffer for
/// OGG; AVAudioSequencer + 16 AVAudioUnitSampler (user SF2, ship-empty) for MIDI.
final class PlayerEngine: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var nowPlaying: String = "Nothing playing"
    @Published var isPlaying = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Float = 0.9 { didSet { applyVolume() } }
    @Published var rate: Float = 1.0 { didSet { applyRate() } }
    @Published var loop = false
    @Published var status: String = ""
    /// File currently previewing via a row preview button, if any.
    @Published var previewURL: URL?
    /// AudioShare-style: when a preview finishes, automatically preview
    /// the next file in the same folder. Persisted.
    @Published var autoPreviewNext: Bool = UserDefaults.standard.bool(forKey: "autoPreviewNext") {
        didSet { UserDefaults.standard.set(autoPreviewNext, forKey: "autoPreviewNext") }
    }
    private var previewQueue: [URL] = []

    private var player: AVAudioPlayer?
    private let engine = AVAudioEngine()
    private var oggNode: AVAudioPlayerNode?
    private var oggBuffer: AVAudioPCMBuffer?
    private var oggStart: Date?
    private var oggOffset: Double = 0
    private var sequencer: AVAudioSequencer?
    private var samplers: [AVAudioUnitSampler] = []
    private var midiStart: Date?
    private var timer: Timer?
    private(set) var soundfontURL: URL?

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    func setSoundfont(_ url: URL) {
        soundfontURL = url
        status = "Soundfont set: \(url.lastPathComponent)"
    }

    func play(_ url: URL, isPreview: Bool = false) {
        if !isPreview { previewURL = nil; previewQueue = []; previewStopWork?.cancel() }
        stopAll()
        nowPlaying = url.lastPathComponent
        switch kind(of: url) {
        case .audio: playAudio(url)
        case .ogg: playOgg(url)
        case .midi: playMidi(url)
        case .soundfont: setSoundfont(url); nowPlaying = "Soundfont loaded"
        case .archive: status = "Zip archive. Use Extract to unzip it into Imports"
        case .other: status = "Unsupported file type"
        }
    }

    private func playAudio(_ url: URL) {
        do {
            player = try AVAudioPlayer(contentsOf: url)
            player?.delegate = self
            player?.enableRate = true
            player?.numberOfLoops = (loop && previewURL == nil) ? -1 : 0
            applyVolume(); applyRate()
            duration = player?.duration ?? 0
            player?.play(); isPlaying = true
        } catch { status = "Could not play: \(error.localizedDescription)" }
    }

    private func playOgg(_ url: URL) {
        var ch: Int32 = 0, sr: Int32 = 0, frames: Int = 0
        guard let raw = cp_decode_ogg(url.path, &ch, &sr, &frames), frames > 0 else {
            status = "Could not decode OGG file"; return
        }
        defer { cp_free(raw) }
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(sr), channels: AVAudioChannelCount(ch)),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)) else {
            status = "OGG format error"; return
        }
        buf.frameLength = AVAudioFrameCount(frames)
        for c in 0..<Int(ch) {
            let dst = buf.floatChannelData![c]
            for i in 0..<frames { dst[i] = raw[i * Int(ch) + c] }
        }
        oggBuffer = buf
        duration = Double(frames) / Double(sr)
        startOgg(from: 0)
    }

    private func startOgg(from offset: Double) {
        guard let buf = oggBuffer else { return }
        let node = AVAudioPlayerNode()
        oggNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: buf.format)
        engine.mainMixerNode.outputVolume = volume
        try? engine.start()
        let startFrame = AVAudioFramePosition(offset * buf.format.sampleRate)
        let count = AVAudioFrameCount(max(0, Int64(buf.frameLength) - startFrame))
        guard count > 0,
              let segment = AVAudioPCMBuffer(pcmFormat: buf.format, frameCapacity: count),
              let src = buf.floatChannelData, let dst = segment.floatChannelData else { return }
        segment.frameLength = count
        for c in 0..<Int(buf.format.channelCount) {
            dst[c].update(from: src[c].advanced(by: Int(startFrame)), count: Int(count))
        }
        node.scheduleBuffer(segment, at: nil,
                             completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isPlaying else { return }
                if self.previewURL != nil { self.finishPreview() }
                else if self.loop { self.startOgg(from: 0) } else { self.isPlaying = false; self.position = self.duration }
            }
        }
        node.play()
        oggStart = Date(); oggOffset = offset; isPlaying = true
    }

    private func playMidi(_ url: URL) {
        guard let sf = soundfontURL else {
            status = "Import an SF2 soundfont first, then play the MIDI file"; return
        }
        samplers = (0..<16).map { _ in AVAudioUnitSampler() }
        for s in samplers {
            engine.attach(s)
            engine.connect(s, to: engine.mainMixerNode, format: nil)
        }
        engine.mainMixerNode.outputVolume = volume
        // Load GM presets: melodic bank 0x79, percussion 0x78 on channel 10.
        for (i, s) in samplers.enumerated() {
            let bank: UInt8 = i == 9 ? 0x78 : 0x79
            try? s.loadSoundBankInstrument(at: sf, program: 0, bankMSB: bank, bankLSB: 0)
        }
        let seq = AVAudioSequencer(audioEngine: engine)
        do {
            try seq.load(from: url, options: [])
            for (i, track) in seq.tracks.enumerated() {
                track.destinationAudioUnit = samplers[min(i, 15)]
            }
            seq.rate = rate
            try engine.start()
            duration = seq.tracks.map { $0.lengthInSeconds }.max() ?? 0
            try seq.start()
            sequencer = seq; midiStart = Date(); isPlaying = true
        } catch { status = "MIDI error: \(error.localizedDescription)" }
    }

    private var previewStopWork: DispatchWorkItem?

    /// AudioShare-style row preview button: tap previews, tap again stops.
    /// `queue` is the playable files in the same folder, in list order,
    /// used by Auto-preview next.
    func togglePreview(_ url: URL, queue: [URL] = []) {
        if previewURL == url && isPlaying {
            stop()
            status = "Preview stopped"
            return
        }
        previewQueue = queue.isEmpty ? [url] : queue
        startPreview(url)
    }

    /// Play a short preview snippet (whole file if short; from a third in
    /// for long audio), then stop or auto-preview the next file.
    func preview(_ url: URL, seconds: Double = 15) {
        previewQueue = [url]
        startPreview(url, seconds: seconds)
    }

    private func startPreview(_ url: URL, seconds: Double = 15) {
        previewStopWork?.cancel()
        previewURL = url
        play(url, isPreview: true)
        previewURL = url
        guard isPlaying else { previewURL = nil; return }
        var start: Double = 0
        if kind(of: url) == .audio, duration > seconds * 2 {
            start = duration / 3
            seek(to: start)
        }
        let remaining = duration > 0 ? max(0.5, duration - start) : seconds
        schedulePreviewStop(after: min(seconds, remaining))
        status = "Previewing \(url.lastPathComponent)"
    }

    private func schedulePreviewStop(after seconds: Double) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.previewURL != nil else { return }
            self.finishPreview()
        }
        previewStopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Preview reached its end (snippet timer or natural finish): either
    /// roll on to the next file in the folder or stop cleanly.
    private func finishPreview() {
        previewStopWork?.cancel()
        guard let current = previewURL else { return }
        if autoPreviewNext,
           let idx = previewQueue.firstIndex(of: current),
           idx + 1 < previewQueue.count {
            startPreview(previewQueue[idx + 1])
        } else {
            stop()
            status = "Preview finished"
        }
    }

    func togglePlayPause() {
        if let p = player {
            if p.isPlaying { p.pause(); isPlaying = false } else { p.play(); isPlaying = true }
        } else if let n = oggNode {
            if isPlaying { position = currentOggPosition(); n.stop(); engine.stop(); isPlaying = false }
            else { startOgg(from: position) }
        } else if let s = sequencer {
            if isPlaying { s.stop(); isPlaying = false } else { try? s.start(); isPlaying = true }
        }
    }

    func stop() {
        previewStopWork?.cancel(); previewURL = nil; previewQueue = []
        stopAll(); position = 0; nowPlaying = "Nothing playing"
    }

    private func stopAll() {
        player?.stop(); player = nil
        oggNode?.stop(); oggNode = nil; oggBuffer = nil
        sequencer?.stop(); sequencer = nil
        for s in samplers { engine.detach(s) }
        samplers = []
        if engine.isRunning { engine.stop() }
        isPlaying = false; position = 0
    }

    func seek(to seconds: Double) {
        if let p = player { p.currentTime = min(max(0, seconds), p.duration) }
        else if oggBuffer != nil { oggNode?.stop(); engine.stop(); startOgg(from: min(max(0, seconds), duration)) }
        else if let s = sequencer { s.currentPositionInSeconds = min(max(0, seconds), duration) }
        position = seconds
    }

    private func currentOggPosition() -> Double {
        guard let start = oggStart else { return oggOffset }
        return min(duration, oggOffset + Date().timeIntervalSince(start) * Double(rate))
    }

    private func tick() {
        if let p = player { position = p.currentTime; isPlaying = p.isPlaying }
        else if oggNode != nil && isPlaying { position = currentOggPosition() }
        else if let s = sequencer { position = s.currentPositionInSeconds }
    }

    private func applyVolume() {
        player?.volume = volume
        engine.mainMixerNode.outputVolume = volume
    }
    private func applyRate() {
        player?.rate = rate
        sequencer?.rate = rate
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if previewURL != nil { finishPreview() } else { isPlaying = false }
    }
}
