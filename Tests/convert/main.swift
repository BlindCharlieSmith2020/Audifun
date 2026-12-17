import Foundation

// Host test for App/ConvertPlan.swift (compiled together by host-tests.sh).
func check(_ cond: Bool, _ name: String) {
    if !cond { print("FAIL: \(name)"); exit(1) }
    print("ok: \(name)")
}

let out = URL(fileURLWithPath: "/tmp/Converted")
let inputs = [URL(fileURLWithPath: "/a/song.mp3"),
              URL(fileURLWithPath: "/b/song.ogg"),
              URL(fileURLWithPath: "/c/theme.mid"),
              URL(fileURLWithPath: "/d/notes.txt")]
check(isConvertible(inputs[0]) && isConvertible(inputs[2]) && !isConvertible(inputs[3]),
      "convertible extensions")

var opts = ConvertOptions(format: .m4a, sampleRate: 44100, bitrateKbps: 192, skipExisting: true)
let jobs = planConversion(inputs: Array(inputs.prefix(3)), outputDir: out, options: opts,
                          existingOutputs: ["theme.m4a"])
check(jobs[0].output.lastPathComponent == "song.m4a" && jobs[0].skipReason == nil, "keep name, new extension")
check(jobs[1].output.lastPathComponent == "song (2).m4a", "batch collision renamed")
check(jobs[2].skipReason == "already exists", "skip existing")

opts.skipExisting = false
let jobs2 = planConversion(inputs: [inputs[2]], outputDir: out, options: opts,
                           existingOutputs: ["theme.m4a"])
check(jobs2[0].skipReason == nil, "overwrite when skip off")

opts.format = .wav
let jobs3 = planConversion(inputs: [inputs[0]], outputDir: out, options: opts, existingOutputs: [])
check(jobs3[0].output.lastPathComponent == "song.wav", "wav extension")

// Folder scan: recursive, sorted, audio+MIDI only.
let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("audifun-scan-test")
try? FileManager.default.removeItem(at: root)
try! FileManager.default.createDirectory(at: root.appendingPathComponent("sub"),
                                         withIntermediateDirectories: true)
for name in ["b.flac", "a.mp3", "readme.txt", "sub/c.mid", "sub/d.sf2"] {
    FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: Data())
}
let scanned = scanForConvertible(folder: root).map { $0.lastPathComponent }
check(scanned == ["a.mp3", "b.flac", "c.mid"], "recursive folder scan: \(scanned)")
try? FileManager.default.removeItem(at: root)
print("convert plan tests passed")
