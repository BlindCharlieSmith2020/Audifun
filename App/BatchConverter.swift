import Foundation
import AVFoundation
import UIKit
import COgg

/// Batch audio converter. One PCM pipeline for every input:
/// AVFoundation-decodable audio, OGG (stb_vorbis), MIDI (offline render
/// through Charlie's imported SF2, ship-empty). Outputs WAV or M4A/AAC.
final class BatchConverter: ObservableObject {
    @Published var isRunning = false
    @Published var total = 0
    @Published var done = 0
    @Published var currentName = ""
    @Published var summary = ""
    private var cancelled = false

    var progressText: String {
        isRunning ? "Converting \(done + 1) of \(total): \(currentName)"
                  : (summary.isEmpty ? "No conversion running" : summary)
    }

    func cancel() { cancelled = true }

    /// inputs may be files and/or folders (folders scanned recursively).
    func convert(inputs: [URL], outputDir: URL, options: ConvertOptions, soundfontURL: URL?) {
        guard !isRunning else { return }
        isRunning = true; cancelled = false; summary = ""; done = 0
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var files: [URL] = []
            var scoped: [URL] = []
            for input in inputs {
                if input.startAccessingSecurityScopedResource() { scoped.append(input) }
                let isDir = (try? input.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir { files += scanForConvertible(folder: input) }
                else if isConvertible(input) { files.append(input) }
            }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            let existing = Set(((try? FileManager.default.contentsOfDirectory(atPath: outputDir.path)) ?? [])
                .map { $0.lowercased() })
            let jobs = planConversion(inputs: files, outputDir: outputDir,
                                      options: options, existingOutputs: existing)
            await MainActor.run { self.total = jobs.count }
            self.announce("Converting \(jobs.count) files to \(options.format.label)")
            var converted = 0, skipped = 0, failed: [String] = []
            for job in jobs {
                if self.cancelled { break }
                await MainActor.run { self.currentName = job.input.lastPathComponent }
                if let reason = job.skipReason {
                    skipped += 1
                    self.announce("Skipped \(job.input.lastPathComponent), \(reason)")
                } else {
                    do {
                        try self.convertOne(job, options: options, soundfontURL: soundfontURL)
                        converted += 1
                        self.announce("Converted \(job.output.lastPathComponent)")
                    } catch {
                        failed.append(job.input.lastPathComponent)
                        self.announce("Failed \(job.input.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                await MainActor.run { self.done += 1 }
            }
            let text = self.cancelled
                ? "Conversion cancelled. \(converted) converted, \(skipped) skipped, \(failed.count) failed."
                : "Conversion finished. \(converted) converted, \(skipped) skipped, \(failed.count) failed."
                    + (failed.isEmpty ? "" : " Failed: \(failed.joined(separator: ", ")).")
                    + " Output is in the Converted folder."
            await MainActor.run { self.summary = text; self.isRunning = false; self.currentName = "" }
            self.announce(text)
        }
    }

    private func announce(_ text: String) {
        DispatchQueue.main.async {
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }

    // MARK: - One file

    private func convertOne(_ job: ConvertJob, options: ConvertOptions, soundfontURL: URL?) throws {
        let tmp = job.output.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: tmp)
        do {
            switch kind(of: job.input) {
            case .audio: try convertAudioFile(job.input, to: tmp, options: options)
            case .ogg: try convertOgg(job.input, to: tmp, options: options)
            case .midi: try renderMidi(job.input, to: tmp, options: options, soundfontURL: soundfontURL)
            default: throw ConvertError.unsupported
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        try? FileManager.default.removeItem(at: job.output)
        try FileManager.default.moveItem(at: tmp, to: job.output)
    }

    enum ConvertError: LocalizedError {
        case unsupported, noSoundfont, decodeFailed
        var errorDescription: String? {
            switch self {
            case .unsupported: return "unsupported file type"
            case .noSoundfont: return "import an SF2 soundfont first"
            case .decodeFailed: return "could not decode file"
            }
        }
    }

    private func outputSettings(format: ConvertFormat, sampleRate: Double,
                                channels: AVAudioChannelCount, bitrateKbps: Int) -> [String: Any] {
        switch format {
        case .wav:
            return [AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleavedKey: false]
        case .m4a:
            return [AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: min(channels, 2),
                    AVEncoderBitRateKey: bitrateKbps * 1000]
        }
    }

    /// Write a whole PCM buffer through a sample-rate/channel converter.
    private func writeBuffer(_ buffer: AVAudioPCMBuffer, to url: URL, options: ConvertOptions) throws {
        let sr = options.sampleRate > 0 ? Double(options.sampleRate) : buffer.format.sampleRate
        let channels = options.format == .m4a ? min(buffer.format.channelCount, 2) : buffer.format.channelCount
        guard let target = AVAudioFormat(standardFormatWithSampleRate: sr, channels: channels) else {
            throw ConvertError.decodeFailed
        }
        let file = try AVAudioFile(forWriting: url,
                                   settings: outputSettings(format: options.format, sampleRate: sr,
                                                            channels: channels, bitrateKbps: options.bitrateKbps),
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        if buffer.format == target {
            try file.write(from: buffer)
            return
        }
        guard let converter = AVAudioConverter(from: buffer.format, to: target) else {
            throw ConvertError.decodeFailed
        }
        let ratio = sr / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4096
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw ConvertError.decodeFailed
        }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        if let error { throw error }
        try file.write(from: out)
    }

    private func convertAudioFile(_ input: URL, to output: URL, options: ConvertOptions) throws {
        let source = try AVAudioFile(forReading: input)
        let sr = options.sampleRate > 0 ? Double(options.sampleRate) : source.processingFormat.sampleRate
        let channels = options.format == .m4a ? min(source.processingFormat.channelCount, 2)
                                              : source.processingFormat.channelCount
        guard let target = AVAudioFormat(standardFormatWithSampleRate: sr, channels: channels),
              let converter = AVAudioConverter(from: source.processingFormat, to: target) else {
            throw ConvertError.decodeFailed
        }
        let file = try AVAudioFile(forWriting: output,
                                   settings: outputSettings(format: options.format, sampleRate: sr,
                                                            channels: channels, bitrateKbps: options.bitrateKbps),
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        // Stream in chunks so long files don't load whole into memory.
        while source.framePosition < source.length {
            if cancelled { throw ConvertError.decodeFailed }
            let chunk = AVAudioFrameCount(min(Int64(16384), source.length - source.framePosition))
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: chunk) else {
                throw ConvertError.decodeFailed
            }
            try source.read(into: inBuf, frameCount: chunk)
            if source.processingFormat == target {
                try file.write(from: inBuf)
                continue
            }
            let capacity = AVAudioFrameCount(Double(inBuf.frameLength) * sr / source.processingFormat.sampleRate) + 4096
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                throw ConvertError.decodeFailed
            }
            var fed = false
            var error: NSError?
            converter.convert(to: outBuf, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return inBuf
            }
            if let error { throw error }
            if outBuf.frameLength > 0 { try file.write(from: outBuf) }
        }
    }

    private func convertOgg(_ input: URL, to output: URL, options: ConvertOptions) throws {
        var ch: Int32 = 0, sr: Int32 = 0, frames: Int = 0
        guard let raw = cp_decode_ogg(input.path, &ch, &sr, &frames), frames > 0 else {
            throw ConvertError.decodeFailed
        }
        defer { cp_free(raw) }
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(sr),
                                      channels: AVAudioChannelCount(ch)),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)) else {
            throw ConvertError.decodeFailed
        }
        buf.frameLength = AVAudioFrameCount(frames)
        for c in 0..<Int(ch) {
            let dst = buf.floatChannelData![c]
            for i in 0..<frames { dst[i] = raw[i * Int(ch) + c] }
        }
        try writeBuffer(buf, to: output, options: options)
    }

    /// MIDI -> audio: offline manual rendering of sequencer + SF2 samplers,
    /// plus a 2-second tail so reverb/decay isn't chopped.
    private func renderMidi(_ input: URL, to output: URL, options: ConvertOptions,
                            soundfontURL: URL?) throws {
        guard let sf = soundfontURL else { throw ConvertError.noSoundfont }
        let sr = options.sampleRate > 0 ? Double(options.sampleRate) : 44100
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) else {
            throw ConvertError.decodeFailed
        }
        let engine = AVAudioEngine()
        let samplers = (0..<16).map { _ in AVAudioUnitSampler() }
        for s in samplers {
            engine.attach(s)
            engine.connect(s, to: engine.mainMixerNode, format: nil)
        }
        for (i, s) in samplers.enumerated() {
            try? s.loadSoundBankInstrument(at: sf, program: 0,
                                           bankMSB: i == 9 ? 0x78 : 0x79, bankLSB: 0)
        }
        let sequencer = AVAudioSequencer(audioEngine: engine)
        try sequencer.load(from: input, options: [])
        for (i, track) in sequencer.tracks.enumerated() {
            track.destinationAudioUnit = samplers[min(i, 15)]
        }
        let duration = (sequencer.tracks.map { $0.lengthInSeconds }.max() ?? 0) + 2.0
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let file = try AVAudioFile(forWriting: output,
                                   settings: outputSettings(format: options.format, sampleRate: sr,
                                                            channels: 2, bitrateKbps: options.bitrateKbps),
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try sequencer.prepareToPlay()
        try engine.start()
        sequencer.currentPositionInSeconds = 0
        try sequencer.start()
        let totalFrames = AVAudioFramePosition(duration * sr)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw ConvertError.decodeFailed
        }
        while engine.manualRenderingSampleTime < totalFrames {
            if cancelled { break }
            let remaining = totalFrames - engine.manualRenderingSampleTime
            let frames = AVAudioFrameCount(min(Int64(4096), remaining))
            let status = try engine.renderOffline(frames, to: buffer)
            if status == .error { throw ConvertError.decodeFailed }
            if buffer.frameLength > 0 { try file.write(from: buffer) }
            if status == .insufficientDataFromInputNode { break }
        }
        sequencer.stop()
        engine.stop()
        engine.disableManualRenderingMode()
    }
}
