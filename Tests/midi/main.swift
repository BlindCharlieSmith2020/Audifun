import Foundation
// Build a tiny SMF: conductor track, piano ch0 program 0, drums ch9.
func vlq(_ v: Int) -> [UInt8] { v < 128 ? [UInt8(v)] : [UInt8(0x80 | (v >> 7)), UInt8(v & 0x7F)] }
func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
    Array(type.utf8) + [UInt8(body.count >> 24), UInt8((body.count >> 16) & 0xFF),
                         UInt8((body.count >> 8) & 0xFF), UInt8(body.count & 0xFF)] + body
}
let header = chunk("MThd", [0,1, 0,3, 0x01,0xE0])
let conductor = chunk("MTrk", [0,0xFF,0x51,3, 0x07,0xA1,0x20, 0,0xFF,0x2F,0])
let piano = chunk("MTrk", [0,0xC0,0, 0,0x90,60,100, 0x83,0x60,0x80,60,0, 0,0xFF,0x2F,0])
let drums = chunk("MTrk", [0,0x99,36,110, 0x83,0x60,0x89,36,0, 0,0xFF,0x2F,0])
let url = URL(fileURLWithPath: "/tmp/audifun-midi-test.mid")
try! Data(header + conductor + piano + drums).write(to: url)
let info = MidiInfo.scan(url)
precondition(info.trackChannels.count == 3, "tracks \(info.trackChannels)")
precondition(info.trackChannels[0] == nil, "conductor has no channel")
precondition(info.trackChannels[1] == 0, "piano channel")
precondition(info.trackChannels[2] == 9, "drum channel")
precondition(info.channelPrograms[0] == 0, "piano program")
print("midi info tests passed")
