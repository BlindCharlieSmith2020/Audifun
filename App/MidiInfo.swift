import Foundation

/// Minimal Standard MIDI File scan: which channel each track uses and
/// the first program change on each channel. AudiFun needs this because
/// AVAudioSequencer routes by TRACK, while General MIDI instruments
/// (and the drum channel) are chosen by CHANNEL. Routing track i to
/// sampler i put the drum track on a melodic preset and ignored every
/// program change; routing by channel fixes both.
struct MidiInfo {
    /// First channel seen on each track, nil for conductor/meta tracks.
    var trackChannels: [Int?] = []
    /// First program number per channel (0-127).
    var channelPrograms: [Int: Int] = [:]

    static func scan(_ url: URL) -> MidiInfo {
        var info = MidiInfo()
        guard let data = try? Data(contentsOf: url), data.count > 14 else { return info }
        let bytes = [UInt8](data)
        func u32(_ i: Int) -> Int {
            (Int(bytes[i]) << 24) | (Int(bytes[i + 1]) << 16) | (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
        }
        guard bytes.count > 8, Array(bytes[0..<4]) == Array("MThd".utf8) else { return info }
        var pos = 8 + u32(4)
        while pos + 8 <= bytes.count {
            let type = Array(bytes[pos..<(pos + 4)])
            let length = u32(pos + 4)
            let start = pos + 8
            let end = min(bytes.count, start + length)
            if type == Array("MTrk".utf8) {
                info.trackChannels.append(scanTrack(bytes, start: start, end: end, info: &info))
            }
            pos = start + length
        }
        return info
    }

    private static func scanTrack(_ bytes: [UInt8], start: Int, end: Int,
                                  info: inout MidiInfo) -> Int? {
        var i = start
        var runningStatus: UInt8 = 0
        var firstChannel: Int? = nil
        func readVLQ() -> Int {
            var value = 0
            while i < end {
                let b = bytes[i]; i += 1
                value = (value << 7) | Int(b & 0x7F)
                if b & 0x80 == 0 { break }
            }
            return value
        }
        while i < end {
            _ = readVLQ() // delta time
            guard i < end else { break }
            var status = bytes[i]
            if status & 0x80 != 0 {
                i += 1
                if status < 0xF0 { runningStatus = status }
            } else {
                status = runningStatus
            }
            switch status {
            case 0xFF: // meta event
                guard i < end else { return firstChannel }
                i += 1 // meta type
                let len = readVLQ()
                i = min(end, i + len)
            case 0xF0, 0xF7: // sysex
                let len = readVLQ()
                i = min(end, i + len)
            case 0x80...0xEF:
                let channel = Int(status & 0x0F)
                if firstChannel == nil { firstChannel = channel }
                let dataBytes = (status & 0xF0 == 0xC0 || status & 0xF0 == 0xD0) ? 1 : 2
                if status & 0xF0 == 0xC0, i < end, info.channelPrograms[channel] == nil {
                    info.channelPrograms[channel] = Int(bytes[i])
                }
                i = min(end, i + dataBytes)
            default:
                return firstChannel
            }
        }
        return firstChannel
    }
}
