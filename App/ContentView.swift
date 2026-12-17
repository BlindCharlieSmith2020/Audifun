import SwiftUI
import UniformTypeIdentifiers

struct LibraryItem: Identifiable {
    let id = UUID()
    let url: URL
    let isFolder: Bool
    var name: String { url.lastPathComponent }
}

final class Library: ObservableObject {
    @Published var items: [LibraryItem] = []
    @Published var folder: URL

    init() {
        folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // Seed friendly folders so Files browsing is organised from day one.
        for name in ["Music", "MIDI", "Soundfonts", "Sounds", "Converted"] {
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent(name),
                                                     withIntermediateDirectories: true)
        }
        reload()
    }

    func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        items = urls.map { u in
            LibraryItem(url: u, isFolder: (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
        }.sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }

    func importFiles(_ urls: [URL]) {
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            let destFolder: String
            switch kind(of: u) {
            case .midi: destFolder = "MIDI"
            case .soundfont: destFolder = "Soundfonts"
            default: destFolder = "Music"
            }
            let dest = folder.appendingPathComponent(destFolder).appendingPathComponent(u.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.copyItem(at: u, to: dest)
        }
        reload()
    }
}

struct ContentView: View {
    @StateObject var engine = PlayerEngine()
    @StateObject var library = Library()
    @StateObject var converter = BatchConverter()
    @State var showingImporter = false
    @State var showingConvertFiles = false
    @State var showingConvertFolder = false
    @State var convertFormat: ConvertFormat = .m4a
    @State var convertSampleRate = 0
    @State var convertBitrate = 192
    @State var skipExisting = true

    var body: some View {
        NavigationStack {
            List {
                Section("Now playing") {
                    Text(engine.nowPlaying)
                        .accessibilityLabel("Now playing: \(engine.nowPlaying)")
                    if !engine.status.isEmpty { Text(engine.status) }
                    HStack {
                        Button(engine.isPlaying ? "Pause" : "Play") { engine.togglePlayPause() }
                        Button("Stop") { engine.stop() }
                        Button(engine.loop ? "Loop on" : "Loop off") { engine.loop.toggle() }
                            .accessibilityLabel(engine.loop ? "Loop is on. Double tap to turn off"
                                                           : "Loop is off. Double tap to turn on")
                    }
                    VStack(alignment: .leading) {
                        Text("Position \(timeString(engine.position)) of \(timeString(engine.duration))")
                        Slider(value: Binding(get: { engine.position },
                                              set: { engine.seek(to: $0) }),
                               in: 0...max(1, engine.duration))
                            .accessibilityLabel("Seek")
                            .accessibilityValue("\(timeString(engine.position)) of \(timeString(engine.duration))")
                    }
                    VStack(alignment: .leading) {
                        Text("Volume")
                        Slider(value: $engine.volume, in: 0...1)
                            .accessibilityLabel("Volume")
                    }
                    VStack(alignment: .leading) {
                        Text("Speed")
                        Slider(value: $engine.rate, in: 0.5...2.0, step: 0.05)
                            .accessibilityLabel("Playback speed")
                            .accessibilityValue(String(format: "%.2f times", engine.rate))
                    }
                }
                Section("Batch converter") {
                    Picker("Convert to", selection: $convertFormat) {
                        ForEach(ConvertFormat.allCases) { f in Text(f.label).tag(f) }
                    }
                    Picker("Sample rate", selection: $convertSampleRate) {
                        Text("Original").tag(0)
                        Text("22050 Hz").tag(22050)
                        Text("44100 Hz").tag(44100)
                        Text("48000 Hz").tag(48000)
                    }
                    if convertFormat == .m4a {
                        Picker("Bitrate", selection: $convertBitrate) {
                            Text("64 kbps").tag(64)
                            Text("128 kbps").tag(128)
                            Text("192 kbps").tag(192)
                            Text("256 kbps").tag(256)
                        }
                    }
                    Toggle("Skip files already converted", isOn: $skipExisting)
                    Button("Choose files to convert") { showingConvertFiles = true }
                        .disabled(converter.isRunning)
                    Button("Choose folder to convert") { showingConvertFolder = true }
                        .disabled(converter.isRunning)
                        .accessibilityHint("Converts every supported audio and MIDI file in the folder and its subfolders")
                    Text(converter.progressText)
                        .accessibilityLabel("Conversion progress: \(converter.progressText)")
                    if converter.isRunning {
                        Button("Cancel conversion") { converter.cancel() }
                    }
                    Text("Output goes to the Converted folder, keeping file names. MIDI files render through your loaded soundfont.")
                }
                Section("Library") {
                    Button("Import files") { showingImporter = true }
                    ForEach(library.items) { item in
                        if item.isFolder {
                            NavigationLink(item.name) {
                                FolderView(engine: engine, folder: item.url)
                            }
                            .accessibilityLabel("Folder \(item.name)")
                        } else {
                            Button(item.name) { engine.play(item.url) }
                                .accessibilityLabel("\(item.name), \(label(for: item.url))")
                                .accessibilityHint("Double tap to play")
                        }
                    }
                }
            }
            .navigationTitle("AudiFun")
            .fileImporter(isPresented: $showingImporter,
                          allowedContentTypes: [.audio, .midi, .data],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { library.importFiles(urls) }
            }
            .fileImporter(isPresented: $showingConvertFiles,
                          allowedContentTypes: [.audio, .midi, UTType(filenameExtension: "ogg") ?? .data],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { startConversion(urls) }
            }
            .fileImporter(isPresented: $showingConvertFolder,
                          allowedContentTypes: [.folder],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result { startConversion(urls) }
            }
            .onOpenURL { url in
                library.importFiles([url])
                if kind(of: url) == .soundfont { engine.setSoundfont(url) } else { engine.play(url) }
            }
        }
    }

    func startConversion(_ urls: [URL]) {
        converter.convert(inputs: urls,
                          outputDir: library.folder.appendingPathComponent("Converted"),
                          options: ConvertOptions(format: convertFormat,
                                                  sampleRate: convertSampleRate,
                                                  bitrateKbps: convertBitrate,
                                                  skipExisting: skipExisting),
                          soundfontURL: engine.soundfontURL)
    }
    func label(for url: URL) -> String {
        switch kind(of: url) {
        case .audio: return "audio file"
        case .ogg: return "OGG file"
        case .midi: return "MIDI file"
        case .soundfont: return "soundfont. Double tap to load"
        case .other: return "file"
        }
    }
    func timeString(_ s: Double) -> String {
        let t = Int(s); return "\(t / 60) minutes \(t % 60) seconds"
    }
}

struct FolderView: View {
    @ObservedObject var engine: PlayerEngine
    let folder: URL
    var items: [LibraryItem] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.map { LibraryItem(url: $0, isFolder: false) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }
    var body: some View {
        List(items) { item in
            Button(item.name) { engine.play(item.url) }
                .accessibilityHint(kind(of: item.url) == .soundfont ? "Double tap to load soundfont"
                                                                     : "Double tap to play")
        }
        .navigationTitle(folder.lastPathComponent)
    }
}
