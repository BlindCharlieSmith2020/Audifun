import Foundation
import AVFoundation
import UIKit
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
    private var samplers: [Int: AVAudioUnitSampler] = [:]
    /// Loaded instruments kept between previews, keyed by
    /// channel-program for the current soundfont. Reloading a large
    /// bank (Arachno-class, ~150 MB) into fresh samplers on every
    /// preview tap blocks the main thread for seconds, during which
    /// VoiceOver announcements cannot speak — MIDI preview appeared
    /// to say and do nothing. Cached samplers stay attached to the
    /// engine; only the sequencer is rebuilt per file.
    private var samplerCache: [String: AVAudioUnitSampler] = [:]
    private var cachedSoundfontPath: String?
    private var midiStart: Date?
    /// True between a MIDI preview tap and playback starting, while
    /// the announcement speaks and instruments load.
    @Published private(set) var isLoadingMidi = false
    private var midiLoadGeneration = 0
    private var timer: Timer?
    @Published private(set) var soundfontURL: URL?
    private var testToneNode: AVAudioPlayerNode?

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        restoreSoundfont()
    }

    func announce(_ message: String) {
        guard !message.isEmpty else { return }
        DispatchQueue.main.async {
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// The loaded soundfont used to live only in memory: quit AudiFun
    /// (or let LiveContainer restart the guest) and MIDI preview went
    /// silent with only an unspoken status line explaining why.
    /// Persist its path relative to Documents, and on launch fall
    /// back to auto-discovering an SF2 already in the library, which
    /// also covers soundfonts copied in through the Files app.
    private func restoreSoundfont() {
        if let rel = UserDefaults.standard.string(forKey: "soundfontRelativePath") {
            let url = documentsURL.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: url.path) {
                soundfontURL = url
                status = "Soundfont loaded: \(url.lastPathComponent)"
                return
            }
        }
        if let found = discoverSoundfont() {
            soundfontURL = found
            persistSoundfont(found)
            status = "Soundfont loaded: \(found.lastPathComponent)"
        }
    }

    private func persistSoundfont(_ url: URL) {
        let docs = documentsURL.path
        if url.path.hasPrefix(docs + "/") {
            UserDefaults.standard.set(String(url.path.dropFirst(docs.count + 1)),
                                      forKey: "soundfontRelativePath")
        }
    }

    /// First SF2/DLS in Documents, preferring the Soundfonts folder.
    func discoverSoundfont() -> URL? {
        let fm = FileManager.default
        let roots = [documentsURL.appendingPathComponent("Soundfonts"), documentsURL]
        for root in roots {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                             options: [.skipsHiddenFiles]) else { continue }
            var found: [URL] = []
            for case let url as URL in walker where kind(of: url) == .soundfont {
                found.append(url)
            }
            if let first = found.sorted(by: { $0.path < $1.path }).first { return first }
        }
        return nil
    }

    /// Settings button: find and load a soundfont already in AudiFun.
    func findAndLoadSoundfont() {
        if let found = discoverSoundfont() {
            setSoundfont(found)
        } else {
            status = "No soundfont found in AudiFun. Copy an SF2 file into the Soundfonts folder in Files, or import one, then try again."
            announce(status)
        }
    }

    private func activateAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    /// Settings button: one second of 440 Hz through the same engine
    /// and audio session MIDI uses, so silence can be split into
    /// "no audio out at all" versus "MIDI/soundfont problem".
    func playTestTone() {
        stopAll()
        activateAudioSession()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100) else {
            status = "Test tone failed: could not create audio buffer"
            announce(status); return
        }
        buffer.frameLength = 44100
        let samples = buffer.floatChannelData![0]
        for i in 0..<44100 {
            let fade = min(1.0, Double(min(i, 44100 - i)) / 4410.0)
            samples[i] = Float(0.3 * fade * sin(2.0 * Double.pi * 440.0 * Double(i) / 44100.0))
        }
        let node = AVAudioPlayerNode()
        testToneNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = volume
        do {
            try engine.start()
            node.scheduleBuffer(buffer, at: nil,
                                 completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.isPlaying = false
                    self?.status = "Test tone finished"
                    self?.announce("Test tone finished")
                }
            }
            node.play()
            isPlaying = true
            nowPlaying = "Test tone, 440 hertz"
            status = "Playing test tone"
            announce(status)
        } catch {
            status = "Test tone failed: \(error.localizedDescription)"
            announce(status)
        }
    }

    func setSoundfont(_ url: URL) {
        soundfontURL = url
        persistSoundfont(url)
        status = "Soundfont loaded: \(url.lastPathComponent). MIDI files will play through it."
        announce(status)
    }

    func play(_ url: URL, isPreview: Bool = false) {
        if !isPreview { previewURL = nil; previewQueue = []; previewStopWork?.cancel() }
        // Direct MIDI play announces before the blocking soundfont
        // load, same as preview. Preview already announced and
        // delayed in startPreview, so it goes straight through.
        if kind(of: url) == .midi && !isPreview {
            status = "Loading MIDI \(url.lastPathComponent). Loading soundfont, please wait"
            announce(status)
            isLoadingMidi = true
            midiLoadGeneration += 1
            let generation = midiLoadGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.midiLoadGeneration == generation else { return }
                self.isLoadingMidi = false
                self.playNow(url, isPreview: false)
            }
            return
        }
        playNow(url, isPreview: isPreview)
    }

    private func playNow(_ url: URL, isPreview: Bool) {
        stopAll()
        activateAudioSession()
        nowPlaying = url.lastPathComponent
        switch kind(of: url) {
        case .audio: playAudio(url)
        case .ogg: playOgg(url)
        case .midi: playMidi(url)
        case .soundfont: setSoundfont(url); nowPlaying = "Soundfont loaded"
        case .archive: status = "Zip archive. Use Extract to unzip it into Imports"; announce(status)
        case .other: status = "Unsupported file type: \(url.lastPathComponent)"; announce(status)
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
        } catch { status = "Could not play \(url.lastPathComponent): \(error.localizedDescription)"; announce(status) }
    }

    private func playOgg(_ url: URL) {
        var ch: Int32 = 0, sr: Int32 = 0, frames: Int = 0
        guard let raw = cp_decode_ogg(url.path, &ch, &sr, &frames), frames > 0 else {
            status = "Could not decode OGG file \(url.lastPathComponent)"; announce(status); return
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
        // Auto-discover before giving up: covers SF2s copied in via
        // Files and any session where the loaded state was lost.
        if soundfontURL == nil || !FileManager.default.fileExists(atPath: soundfontURL!.path) {
            if let found = discoverSoundfont() {
                soundfontURL = found
                persistSoundfont(found)
            }
        }
        guard let sf = soundfontURL else {
            status = "No soundfont loaded, so \(url.lastPathComponent) cannot play. Copy an SF2 file into AudiFun's Soundfonts folder in Files, or import one, then tap it in the Soundfonts folder to load it. Settings shows whether a soundfont is loaded."
            announce(status)
            return
        }
        // Validate the SF2 header so a truncated or wrong file fails
        // loudly instead of as silence.
        if let handle = try? FileHandle(forReadingFrom: sf) {
            let head = handle.readData(ofLength: 12)
            try? handle.close()
            let riff = head.count >= 12
                && Array(head[0..<4]) == Array("RIFF".utf8)
                && Array(head[8..<12]) == Array("sfbk".utf8)
            let dls = sf.pathExtension.lowercased() == "dls"
            if !riff && !dls {
                status = "Soundfont \(sf.lastPathComponent) does not look like a valid SF2 file. Load a different soundfont in the Soundfonts folder."
                announce(status)
                return
            }
        }
        let info = MidiInfo.scan(url)
        // Only instantiate/load samplers for channels the file uses.
        // Loading a large SF2 (Arachno-class banks are ~150 MB) into
        // all 16 samplers multiplies memory and can fail or get the
        // guest killed; a typical MIDI uses 3-5 channels.
        let usedChannels = Array(Set(info.trackChannels.compactMap { $0 })).sorted()
        let channels = usedChannels.isEmpty ? [0] : usedChannels
        // A different soundfont invalidates every cached instrument.
        if cachedSoundfontPath != sf.path {
            for sampler in samplerCache.values { engine.detach(sampler) }
            samplerCache = [:]
            cachedSoundfontPath = sf.path
        }
        samplers = [:]
        engine.mainMixerNode.outputVolume = volume
        var loadedPresets = 0
        var firstLoadError: String?
        for channel in channels {
            let program = UInt8(clamping: info.channelPrograms[channel] ?? 0)
            let cacheKey = "\(channel)-\(program)"
            if let cached = samplerCache[cacheKey] {
                samplers[channel] = cached
                loadedPresets += 1
                continue
            }
            let sampler = AVAudioUnitSampler()
            sampler.masterGain = 0
            engine.attach(sampler)
            engine.connect(sampler, to: engine.mainMixerNode, format: nil)
            samplers[channel] = sampler
            // GM melodic/percussion bank selectors, then plain bank 0
            // for SF2s that only expose presets there, then program 0.
            let attempts: [(bank: UInt8, prog: UInt8)] = channel == 9
                ? [(UInt8(0x78), program), (UInt8(0x78), UInt8(0)), (UInt8(0), program)]
                : [(UInt8(0x79), program), (UInt8(0), program), (UInt8(0x79), UInt8(0)), (UInt8(0), UInt8(0))]
            var loaded = false
            for attempt in attempts {
                let bank = attempt.bank; let prog = attempt.prog
                do {
                    try sampler.loadSoundBankInstrument(at: sf, program: prog,
                                                        bankMSB: bank, bankLSB: 0)
                    loaded = true
                    break
                } catch {
                    if firstLoadError == nil { firstLoadError = error.localizedDescription }
                }
            }
            if loaded {
                loadedPresets += 1
                samplerCache[cacheKey] = sampler
            } else {
                engine.detach(sampler)
                samplers[channel] = nil
            }
        }
        if loadedPresets == 0 {
            status = "Could not load any instruments from soundfont \(sf.lastPathComponent)\(firstLoadError.map { ": \($0)" } ?? ""). Try a different SF2 file."
            announce(status)
            return
        }
        let seq = AVAudioSequencer(audioEngine: engine)
        do {
            try seq.load(from: url, options: [])
            for (i, track) in seq.tracks.enumerated() {
                // Route by the track's MIDI channel, not track index:
                // conductor tracks have no channel, drum tracks must
                // reach the percussion sampler.
                let channel = (i < info.trackChannels.count ? info.trackChannels[i] : nil) ?? channels[0]
                track.destinationAudioUnit = samplers[channel] ?? samplers[channels[0]]
            }
            seq.rate = rate
            seq.currentPositionInSeconds = 0
            seq.prepareToPlay()
            engine.prepare()
            try engine.start()
            duration = seq.tracks.map { $0.lengthInSeconds }.max() ?? 0
            try seq.start()
            sequencer = seq; midiStart = Date(); isPlaying = seq.isPlaying
            if isPlaying {
                status = "Playing MIDI \(url.lastPathComponent) through soundfont \(sf.lastPathComponent), \(loadedPresets) instrument\(loadedPresets == 1 ? "" : "s") loaded"
                announce(status)
            } else {
                status = "MIDI \(url.lastPathComponent) did not start. Soundfont \(sf.lastPathComponent) is loaded. Try Play again, or the test tone in Settings."
                announce(status)
            }
        } catch {
            status = "MIDI error playing \(url.lastPathComponent): \(error.localizedDescription)"
            announce(status)
        }
    }

    private var previewStopWork: DispatchWorkItem?

    /// AudioShare-style row preview button: tap previews, tap again stops.
    /// `queue` is the playable files in the same folder, in list order,
    /// used by Auto-preview next.
    func togglePreview(_ url: URL, queue: [URL] = []) {
        if previewURL == url && (isPlaying || isLoadingMidi) {
            stop()
            status = "Preview stopped"; announce(status)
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
        // Announce first, for every kind including MIDI. Previously
        // MIDI was excluded here and relied on playMidi's later
        // announcement, but loading a large soundfont blocks the
        // main thread, so that announcement could be delayed past
        // usefulness or never heard — wav said "Previewing", MIDI
        // said nothing.
        if kind(of: url) == .midi {
            status = "Previewing \(url.lastPathComponent). Loading soundfont, please wait"
            announce(status)
            isLoadingMidi = true
            midiLoadGeneration += 1
            let generation = midiLoadGeneration
            // Give VoiceOver a moment to speak before the synchronous
            // instrument load blocks the main thread.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.midiLoadGeneration == generation,
                      self.previewURL == url else { return }
                self.play(url, isPreview: true)
                self.previewURL = url
                self.isLoadingMidi = false
                guard self.isPlaying else { self.previewURL = nil; return }
                let remaining = self.duration > 0 ? max(0.5, self.duration) : seconds
                self.schedulePreviewStop(after: min(seconds, remaining))
            }
            return
        }
        status = "Previewing \(url.lastPathComponent)"
        announce(status)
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
            status = "Preview finished"; announce(status)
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
        midiLoadGeneration += 1; isLoadingMidi = false
        stopAll(); position = 0; nowPlaying = "Nothing playing"
    }

    private func stopAll() {
        player?.stop(); player = nil
        oggNode?.stop(); oggNode = nil; oggBuffer = nil
        if let node = testToneNode { node.stop(); engine.detach(node); testToneNode = nil }
        sequencer?.stop(); sequencer = nil
        // Samplers stay attached in samplerCache so the next MIDI
        // preview does not reload the whole soundfont.
        samplers = [:]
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
        else if let s = sequencer {
            position = s.currentPositionInSeconds
            // Natural MIDI end: announce it like audio previews do,
            // instead of leaving isPlaying/preview state stale until
            // the snippet timer eventually fires.
            if isPlaying, let start = midiStart,
               Date().timeIntervalSince(start) > 1.5,
               duration > 0, !s.isPlaying,
               position >= duration - 0.5 {
                if previewURL != nil { finishPreview() }
                else {
                    isPlaying = false
                    status = "MIDI finished"; announce(status)
                }
            }
        }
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
