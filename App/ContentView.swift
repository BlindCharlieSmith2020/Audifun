import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LibraryItem: Identifiable {
    let id = UUID()
    let url: URL
    let isFolder: Bool
    var name: String { url.lastPathComponent }
}

final class Library: ObservableObject {
    @Published var items: [LibraryItem] = []
    @Published var folder: URL
    @Published var importStatus: String = ""

    init() {
        folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // Seed friendly folders so Files browsing is organised from day one.
        for name in ["Music", "MIDI", "Soundfonts", "Sounds", "Converted", "Imports"] {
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

    /// Imports files picked from Files, iCloud Drive, Dropbox or any other
    /// Files provider (the document picker shows every enabled location).
    /// Zip archives are extracted into Imports/<archive name>/.
    @discardableResult
    func importFiles(_ urls: [URL]) -> [URL] {
        var notes: [String] = []
        var destinations: [URL] = []
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            if isDirectory(u) {
                let (note, dest) = copyFolder(u)
                notes.append(note)
                if let dest { destinations.append(dest) }
                continue
            }
            if kind(of: u) == .archive {
                notes.append(extractArchive(u))
                continue
            }
            let destFolder: String
            switch kind(of: u) {
            case .midi: destFolder = "MIDI"
            case .soundfont: destFolder = "Soundfonts"
            default: destFolder = "Music"
            }
            let dest = uniqueDestination(folder.appendingPathComponent(destFolder)
                .appendingPathComponent(u.lastPathComponent))
            do {
                try FileManager.default.copyItem(at: u, to: dest)
                destinations.append(dest)
                notes.append("Imported \(u.lastPathComponent)")
            } catch {
                notes.append("Could not import \(u.lastPathComponent): \(error.localizedDescription)")
            }
        }
        importStatus = notes.joined(separator: ". ")
        announce(importStatus)
        reload()
        return destinations
    }

    /// Copies a whole folder (from Files/iCloud/Dropbox) into Imports/,
    /// preserving its structure recursively. Zips inside are left as
    /// files; extract them from their detail screen.
    func importFolder(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        importStatus = copyFolder(url).note
        announce(importStatus)
        reload()
    }

    /// Import every file sitting beside a chosen file, if the picker
    /// granted access to the parent folder. iOS usually scopes access
    /// to the picked file only, so this can honestly fail; the folder
    /// picker and zip routes remain the reliable ones.
    func importBesideFile(_ url: URL) -> [URL] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let parent = url.deletingLastPathComponent()
        let parentScoped = parent.startAccessingSecurityScopedResource()
        defer { if parentScoped { parent.stopAccessingSecurityScopedResource() } }
        guard let siblings = try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey]),
              siblings.count > 1 else {
            importStatus = "iOS only gave AudiFun access to \(url.lastPathComponent) itself, not the files beside it. Use Import a whole folder, or zip the folder in Files and import the zip."
            announce(importStatus)
            return importFiles([url])
        }
        return importFiles(siblings)
    }

    func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    /// Recursive folder copy into Imports/. Caller holds security scope.
    private func copyFolder(_ url: URL) -> (note: String, dest: URL?) {
        let dest = uniqueDestination(folder.appendingPathComponent("Imports")
            .appendingPathComponent(url.lastPathComponent))
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            let count = countFiles(in: dest)
            return ("Imported folder \(url.lastPathComponent) into Imports, \(count) files", dest)
        } catch {
            return ("Could not import folder \(url.lastPathComponent): \(error.localizedDescription)", nil)
        }
    }

    private func countFiles(in folder: URL) -> Int {
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return 0 }
        var n = 0
        for case let url as URL in walker {
            if !isDirectory(url) { n += 1 }
        }
        return n
    }

    @discardableResult
    func extractArchive(_ url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        let dest = uniqueDestination(folder.appendingPathComponent("Imports")
            .appendingPathComponent(base))
        do {
            let result = try ZipExtractor.extract(zipURL: url, to: dest)
            var note = "Extracted \(result.extracted.count) files from \(url.lastPathComponent) into Imports/\(dest.lastPathComponent)"
            if !result.skipped.isEmpty {
                note += ". Skipped \(result.skipped.count): " + result.skipped.prefix(5).joined(separator: ", ")
            }
            return note
        } catch {
            return "Could not extract \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private func uniqueDestination(_ url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    private func announce(_ message: String) {
        guard !message.isEmpty else { return }
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

struct ContentView: View {
    @StateObject var engine = PlayerEngine()
    @StateObject var library = Library()
    @StateObject var converter = BatchConverter()
    @State var importerMode: ImportMode? = nil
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
                Section("Settings") {
                    Toggle("Auto-preview next", isOn: $engine.autoPreviewNext)
                        .accessibilityHint("Automatically play next file when using the preview-play button")
                    Text("Each audio or MIDI file has a Preview button. Tap it to hear a snippet, or the whole file if it is short. Tap again to stop.")
                    Text(engine.soundfontURL.map { "Soundfont loaded: \($0.lastPathComponent)" }
                         ?? "No soundfont loaded. Import an SF2 file, then tap it in the Soundfonts folder to load it for MIDI playback.")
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
                Section("Import") {
                    Button("Import a whole folder") { importerMode = .folder }
                        .accessibilityHint("Opens the picker. Go into the folder you want, then tap Open at the top. The whole folder copies into Imports with everything inside")
                    Button("Import files and folders from Files, iCloud or Dropbox") { importerMode = .filesAndFolders }
                        .accessibilityHint("Opens the picker. Tapping one file imports just that file. If Select circles appear, tick several files or folders, then tap Open. Zip archives are extracted automatically")
                    Button("Import everything beside a chosen file") { importerMode = .besideFile }
                        .accessibilityHint("Pick any one file inside a folder. AudiFun tries to import its neighbours too. If iOS blocks that, it imports the chosen file and says so")
                    Text("Whole folder: tap Import a whole folder, go into the folder, then tap Open. That needs no Select button.")
                    Text("Zip fallback, always works: in the Files app, long-press the folder, choose Compress, then share the zip to AudiFun or import it here. AudiFun extracts it into Imports.")
                    if !library.importStatus.isEmpty {
                        Text(library.importStatus)
                            .accessibilityLabel("Import status: \(library.importStatus)")
                    }
                    Text("Dropbox: install the Dropbox app, sign in, then enable Dropbox in Files under Browse, More, Edit. It then appears as a location in the import picker. No separate AudiFun Dropbox login is needed.")
                }
                Section("Library") {
                    ForEach(library.items) { item in
                        if item.isFolder {
                            NavigationLink(item.name) {
                                FolderView(engine: engine, library: library, folder: item.url)
                            }
                            .accessibilityLabel("Folder \(item.name)")
                        } else {
                            FileRow(engine: engine, library: library, url: item.url,
                                    siblings: library.items.filter { !$0.isFolder }.map(\.url))
                        }
                    }
                }
            }
            .navigationTitle("AudiFun")
            // UIKit picker, not SwiftUI fileImporter: a folder-only
            // fileImporter left Open greyed out inside folders on
            // device (and as a LiveContainer guest). A multi-select
            // .item picker lets Charlie tick files AND folders with
            // Select mode circles, then Open.
            .sheet(item: $importerMode) { mode in
                DocumentPicker(mode: mode) { urls in
                    importerMode = nil
                    let destinations = mode == .besideFile
                        ? urls.flatMap { library.importBesideFile($0) }
                        : library.importFiles(urls)
                    if let sf = findSoundfont(in: destinations) {
                        engine.setSoundfont(sf)
                    }
                } onCancel: { importerMode = nil }
            }
            .fileImporter(isPresented: $showingConvertFiles,
                          allowedContentTypes: [.audio, .midi, UTType(filenameExtension: "ogg") ?? .data],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { startConversion(urls) }
            }
            .sheet(isPresented: $showingConvertFolder) {
                DocumentPicker(mode: .folder) { urls in
                    showingConvertFolder = false
                    startConversion(urls)
                } onCancel: { showingConvertFolder = false }
            }
            .onOpenURL { url in
                // Share / Open-in from Files: single files, zips, and
                // folders where iOS offers them.
                let destinations = library.importFiles([url])
                if let sf = findSoundfont(in: destinations) {
                    engine.setSoundfont(sf)
                } else if !library.isDirectory(url), kind(of: url) != .archive,
                          let first = destinations.first {
                    engine.play(first)
                }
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
        case .archive: return "zip archive"
        case .other: return "file"
        }
    }
    func timeString(_ s: Double) -> String {
        let t = Int(s); return "\(t / 60) minutes \(t % 60) seconds"
    }

    /// First SF2 among imported files, searching imported folders too.
    func findSoundfont(in destinations: [URL]) -> URL? {
        for dest in destinations {
            if kind(of: dest) == .soundfont { return dest }
            if library.isDirectory(dest),
               let walker = FileManager.default.enumerator(at: dest, includingPropertiesForKeys: nil) {
                for case let url as URL in walker where kind(of: url) == .soundfont {
                    return url
                }
            }
        }
        return nil
    }
}

enum ImportMode: String, Identifiable {
    case folder, filesAndFolders, besideFile
    var id: String { rawValue }
}

/// Document picker presented as a proper modal from a host view
/// controller, NOT embedded in a SwiftUI sheet. Embedding it broke
/// the picker's own navigation bar on device (no More button on the
/// first screen, no Select inside folders, as a LiveContainer
/// guest). Modes avoid depending on Select mode at all:
/// - folder: single folder type; navigate INTO the folder, tap Open.
/// - filesAndFolders: multi-select .item; tapping one file imports
///   just it even if Select circles never appear.
/// - besideFile: single file; caller tries importing neighbours.
struct DocumentPicker: UIViewControllerRepresentable {
    var mode: ImportMode
    var onPick: ([URL]) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIViewController {
        let host = PickerHostViewController()
        host.onAppear = { [weak host] in
            guard let host, !context.coordinator.presented else { return }
            context.coordinator.presented = true
            let types: [UTType] = mode == .folder ? [.folder] : [.item]
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: types,
                                                        asCopy: false)
            picker.allowsMultipleSelection = (mode == .filesAndFolders)
            picker.shouldShowFileExtensions = true
            picker.delegate = context.coordinator
            picker.modalPresentationStyle = .fullScreen
            host.present(picker, animated: true)
        }
        return host
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        var presented = false
        init(_ parent: DocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            controller.dismiss(animated: true) { self.parent.onPick(urls) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            controller.dismiss(animated: true) { self.parent.onCancel() }
        }
    }
}

final class PickerHostViewController: UIViewController {
    var onAppear: (() -> Void)?
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onAppear?()
    }
}

struct FolderView: View {
    @ObservedObject var engine: PlayerEngine
    @ObservedObject var library: Library
    let folder: URL
    var items: [LibraryItem] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return urls.map { u in
            LibraryItem(url: u, isFolder: (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
        }.sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }
    var body: some View {
        List(items) { item in
            if item.isFolder {
                NavigationLink(item.name) {
                    FolderView(engine: engine, library: library, folder: item.url)
                }
                .accessibilityLabel("Folder \(item.name)")
            } else {
                FileRow(engine: engine, library: library, url: item.url,
                        siblings: items.filter { !$0.isFolder }.map(\.url))
            }
        }
        .navigationTitle(folder.lastPathComponent)
    }
}

/// One library file: tap plays/loads; the Preview button on the row
/// (AudioShare-style) plays a snippet, tap again stops, and with
/// Auto-preview next on it rolls through the folder. Swipe or long-press
/// actions give Details and Quick Look.
struct FileRow: View {
    @ObservedObject var engine: PlayerEngine
    @ObservedObject var library: Library
    let url: URL
    var siblings: [URL] = []
    @State var showingDetail = false
    @State var showingQuickLook = false

    var isPreviewing: Bool { engine.previewURL == url && engine.isPlaying }
    var canPreview: Bool { [.audio, .ogg, .midi].contains(kind(of: url)) }
    var previewQueue: [URL] {
        let playable = siblings.filter { [.audio, .ogg, .midi].contains(kind(of: $0)) }
        return playable.contains(url) ? playable : [url]
    }

    var body: some View {
        HStack {
            Button(url.lastPathComponent) { activate() }
                .accessibilityLabel("\(url.lastPathComponent), \(FilePreview.kindDescription(url))")
                .accessibilityHint(hint)
            Spacer()
            if canPreview {
                Button {
                    engine.togglePreview(url, queue: previewQueue)
                } label: {
                    Image(systemName: isPreviewing ? "stop.circle.fill" : "play.circle")
                        .imageScale(.large)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isPreviewing ? "Stop preview \(url.lastPathComponent)"
                                                  : "Preview \(url.lastPathComponent)")
                .accessibilityHint(isPreviewing ? "Stops the preview"
                                                 : "Plays a snippet, or the whole file if it is short")
            }
        }
        .accessibilityActions {
            if canPreview {
                Button(isPreviewing ? "Stop preview" : "Preview snippet") {
                    engine.togglePreview(url, queue: previewQueue)
                }
            }
            Button("File details") { showingDetail = true }
            Button("Quick Look preview") { showingQuickLook = true }
            if kind(of: url) == .archive {
                Button("Extract zip archive") {
                    library.importStatus = library.extractArchive(url)
                    library.reload()
                }
            }
        }
        .contextMenu {
            Button("Play") { activate() }
            if canPreview {
                Button(isPreviewing ? "Stop preview" : "Preview snippet") {
                    engine.togglePreview(url, queue: previewQueue)
                }
            }
            Button("File details") { showingDetail = true }
            Button("Quick Look preview") { showingQuickLook = true }
            if kind(of: url) == .archive {
                Button("Extract zip archive") {
                    library.importStatus = library.extractArchive(url)
                    library.reload()
                }
            }
        }
        .sheet(isPresented: $showingDetail) {
            FileDetailView(engine: engine, library: library, url: url)
        }
        .sheet(isPresented: $showingQuickLook) {
            QuickLookSheet(url: url)
                .accessibilityLabel("Quick Look preview of \(url.lastPathComponent)")
        }
    }

    var hint: String {
        switch kind(of: url) {
        case .soundfont: return "Double tap to load soundfont. Actions include details"
        case .archive: return "Double tap to extract into Imports. Actions include details"
        default: return "Double tap to play. Preview button plays a snippet"
        }
    }

    func activate() {
        if kind(of: url) == .archive {
            library.importStatus = library.extractArchive(url)
            UIAccessibility.post(notification: .announcement, argument: library.importStatus)
            library.reload()
        } else {
            engine.play(url)
        }
    }
}

struct FileDetailView: View {
    @ObservedObject var engine: PlayerEngine
    @ObservedObject var library: Library
    let url: URL
    @State var metadata: FileMetadata?
    @State var showingQuickLook = false
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("File details") {
                    if let metadata {
                        ForEach(metadata.lines, id: \.self) { line in Text(line) }
                    } else {
                        Text("Reading file details…")
                    }
                }
                Section("Actions") {
                    if kind(of: url) == .archive {
                        Button("Extract zip archive into Imports") {
                            library.importStatus = library.extractArchive(url)
                            UIAccessibility.post(notification: .announcement,
                                                 argument: library.importStatus)
                            library.reload()
                        }
                    } else if kind(of: url) == .soundfont {
                        Button("Load soundfont") { engine.setSoundfont(url) }
                    } else {
                        Button("Play") { engine.play(url) }
                        Button("Preview snippet, 15 seconds") { engine.preview(url) }
                    }
                    Button("Quick Look preview") { showingQuickLook = true }
                    Button("Stop playback") { engine.stop() }
                }
            }
            .navigationTitle(url.lastPathComponent)
            .toolbar {
                Button("Done") { dismiss() }
                    .accessibilityLabel("Close file details")
            }
            .sheet(isPresented: $showingQuickLook) {
                QuickLookSheet(url: url)
                    .accessibilityLabel("Quick Look preview of \(url.lastPathComponent)")
            }
            .task { metadata = await FilePreview.metadata(for: url) }
        }
    }
}
