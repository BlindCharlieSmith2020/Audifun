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
    @Published var importRunning = false
    @Published var importProgressFraction: Double = 0
    @Published var importProgressText: String = ""
    @Published var importCurrentFile: String = ""
    @Published var importLog: [String] = []
    @Published var scanStatus: String = ""
    @Published var scanningFiles = false
    var knownPaths: Set<String> = []
    var importCancelFlag = ImportCancelFlag()
    var lastAnnouncedPercent = -1

    init() {
        folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // Seed friendly folders so Files browsing is organised from day one.
        // AudiFun's library IS its Documents folder, and Info.plist sets
        // UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace, so a
        // real (AltStore) install shows as Files -> On My iPhone -> AudiFun
        // with these folders inside, like AudioShare. As a LiveContainer
        // guest there is no AudiFun entry in Files (iOS only lists real
        // installs); the same Documents folder then lives inside
        // LiveContainer's own Files folder, under Data/Application/<UUID>/
        // Documents. The marker file below makes that folder recognisable.
        for name in ["Music", "MIDI", "Soundfonts", "Sounds", "Converted", "Imports"] {
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent(name),
                                                     withIntermediateDirectories: true)
        }
        let marker = folder.appendingPathComponent("AUDIFUN - copy files and folders here.txt")
        if !FileManager.default.fileExists(atPath: marker.path) {
            let text = """
            This is AudiFun's Documents folder.

            Copy audio, MIDI, OGG, SF2, zip files or whole folders in here
            (or into Music, MIDI, Soundfonts, Sounds or Imports), then open
            AudiFun. It rescans this folder every time it comes to the
            foreground and announces anything new it finds. Zip archives
            copied here are extracted into Imports automatically.

            Real install: Files -> On My iPhone -> AudiFun.
            LiveContainer guest: Files -> On My iPhone -> LiveContainer ->
            Data -> Application -> (the folder containing this file) ->
            Documents. AudiFun itself does not get its own Files entry as a
            guest; only real installs do.
            """
            try? text.write(to: marker, atomically: true, encoding: .utf8)
        }
        reload()
    }

    func reload() {
        reloadItems()
        knownPaths = recursiveRelativePaths()
    }

    func reloadItems() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        items = urls.map { u in
            LibraryItem(url: u, isFolder: (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
        }.sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }

    /// Every file and folder under Documents, as relative paths.
    /// Used to spot items Charlie copied in through the Files app.
    func recursiveRelativePaths(progress: ((Int) -> Void)? = nil) -> Set<String> {
        var paths: Set<String> = []
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]) else { return paths }
        for case let url as URL in walker {
            if url.lastPathComponent == ".DS_Store" { continue }
            paths.insert(String(url.path.dropFirst(folder.path.count + 1)))
            if paths.count % 500 == 0 { progress?(paths.count) }
            // Cap: beyond this, tracking every path costs more memory
            // than it saves; folder views list lazily regardless.
            if paths.count >= 30000 { break }
        }
        return paths
    }

    /// Rescan Documents for items copied in via the Files app.
    /// Runs on every return to the foreground and from the
    /// "Check for files copied in Files" button. Announces progress
    /// while scanning a big library and a summary of anything new;
    /// newly copied zip archives are extracted into Imports with the
    /// usual import progress.
    func rescanFromFiles(manual: Bool = false) {
        guard !scanningFiles, !importRunning else { return }
        scanningFiles = true
        scanStatus = "Checking AudiFun folder for files copied in Files…"
        if manual { announce(scanStatus) }
        let root = folder
        let known = knownPaths
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var current: Set<String> = []
            if let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]) {
                for case let url as URL in walker {
                    if url.lastPathComponent == ".DS_Store" { continue }
                    if current.count >= 30000 { break }
                    current.insert(String(url.path.dropFirst(root.path.count + 1)))
                    if current.count % 500 == 0 {
                        let n = current.count
                        DispatchQueue.main.async {
                            self.scanStatus = "Checking AudiFun folder: \(n) items found so far…"
                        }
                    }
                }
            }
            let newPaths = current.subtracting(known).sorted()
            DispatchQueue.main.async {
                self.scanningFiles = false
                self.knownPaths = current
                self.reloadItems()
                if newPaths.isEmpty {
                    self.scanStatus = "Checked AudiFun folder: \(current.count) items, nothing new copied in Files."
                    if manual { self.announce(self.scanStatus) }
                    return
                }
                let topLevel = newPaths.filter { !$0.contains("/") }
                let names = (topLevel.isEmpty ? newPaths : topLevel)
                    .prefix(5).map { ($0 as NSString).lastPathComponent }
                var summary = "Found \(newPaths.count) new item\(newPaths.count == 1 ? "" : "s") copied in Files: \(names.joined(separator: ", "))"
                if names.count < topLevel.count { summary += ", and more" }
                summary += ". Library updated."
                self.scanStatus = summary
                self.announce(summary)
                self.logImport(summary)
                // Zips copied in through Files extract automatically,
                // with the normal spoken import progress.
                let zips = newPaths
                    .filter { $0.lowercased().hasSuffix(".zip") }
                    .map { root.appendingPathComponent($0) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                if !zips.isEmpty {
                    self.announce("Extracting \(zips.count) zip archive\(zips.count == 1 ? "" : "s") copied in Files into Imports.")
                    self.importFilesAsync(zips) { [weak self] _ in
                        self?.knownPaths = self?.recursiveRelativePaths() ?? []
                        self?.reloadItems()
                    }
                }
            }
        }
    }

    func copyDocumentsPath() {
        UIPasteboard.general.string = folder.path
        announce("AudiFun Documents path copied: \(folder.path)")
        scanStatus = "Documents path copied: \(folder.path)"
    }

    /// Import every file sitting beside a chosen file, if the picker
    /// granted access to the parent folder. iOS usually scopes access
    /// to the picked file only, so this can honestly fail; the folder
    /// picker and zip routes remain the reliable ones.
    func importBesideFileAsync(_ url: URL, completion: @escaping ([URL]) -> Void) {
        let scoped = url.startAccessingSecurityScopedResource()
        let parent = url.deletingLastPathComponent()
        let parentScoped = parent.startAccessingSecurityScopedResource()
        let siblings = (try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        if siblings.count <= 1 {
            if parentScoped { parent.stopAccessingSecurityScopedResource() }
            if scoped { url.stopAccessingSecurityScopedResource() }
            importStatus = "iOS only gave AudiFun access to \(url.lastPathComponent) itself, not the files beside it. Importing just that file. Use Import a whole folder for the rest."
            announce(importStatus)
            logImport(importStatus)
            importFilesAsync([url], completion: completion)
        } else {
            // Hold scope until async import finishes.
            importFilesAsync(siblings) { destinations in
                if parentScoped { parent.stopAccessingSecurityScopedResource() }
                if scoped { url.stopAccessingSecurityScopedResource() }
                completion(destinations)
            }
        }
    }

    func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    func uniqueDestination(_ url: URL) -> URL {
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

    func announce(_ message: String) {
        guard !message.isEmpty else { return }
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) var scenePhase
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
    @State var libraryShown = 200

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
                         ?? "No soundfont loaded. Copy an SF2 file into the Soundfonts folder in Files, or import one, then tap Find soundfont below or tap the SF2 in the Soundfonts folder.")
                    Button("Find soundfont in AudiFun folder") { engine.findAndLoadSoundfont() }
                        .accessibilityHint("Searches AudiFun's folders for an SF2 soundfont and loads it for MIDI playback, announcing the result")
                    Button("Play test tone") { engine.playTestTone() }
                        .accessibilityHint("Plays one second of 440 hertz through the same audio path as MIDI. If you hear this but not MIDI, the problem is the soundfont or MIDI file, not the speaker")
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
                    if library.importRunning {
                        ProgressView(value: library.importProgressFraction)
                            .accessibilityLabel("Import progress")
                            .accessibilityValue("\(Int(library.importProgressFraction * 100)) percent")
                        Text(library.importProgressText)
                            .accessibilityLabel("Import progress: \(library.importProgressText)")
                        if !library.importCurrentFile.isEmpty {
                            Text("Current file: \(library.importCurrentFile)")
                        }
                        Button("Cancel import") { library.cancelImport() }
                    }
                    if !library.importStatus.isEmpty {
                        Text(library.importStatus)
                            .accessibilityLabel("Import status: \(library.importStatus)")
                    }
                    Button("Copy import diagnostics") { library.copyDiagnostics() }
                        .accessibilityHint("Copies version, free space, library contents and the import log, to paste to Charlotte if an import fails")
                    if !library.importLog.isEmpty {
                        Text("Import log, latest last:")
                        ForEach(Array(library.importLog.suffix(15).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption)
                        }
                    }
                    Text("Dropbox: install the Dropbox app, sign in, then enable Dropbox in Files under Browse, More, Edit. It then appears as a location in the import picker. No separate AudiFun Dropbox login is needed.")
                }
                Section("Files app") {
                    Text("AudiFun shows in the Files app like AudioShare when it is a real install: Files, On My iPhone, AudiFun. Copy files or whole folders in there, then come back here. AudiFun rescans its folder every time it returns to the foreground and announces anything new. Zip archives copied in are extracted into Imports automatically.")
                    Text("In LiveContainer, AudiFun is a guest, so iOS gives it no AudiFun entry of its own in Files. Its folder is inside LiveContainer instead: Files, On My iPhone, LiveContainer, Data, Application, then the folder that contains Documents with a file called AUDIFUN - copy files and folders here. Copy into that Documents folder, or into its Music, MIDI, Soundfonts, Sounds or Imports folders.")
                    Button("Check for files copied in Files") { library.rescanFromFiles(manual: true) }
                        .disabled(library.scanningFiles || library.importRunning)
                        .accessibilityHint("Rescans the AudiFun folder and announces anything new copied in through the Files app")
                    Button("Copy AudiFun Documents path") { library.copyDocumentsPath() }
                        .accessibilityHint("Copies the exact folder path AudiFun is using, to paste to Charlotte or compare with the Files app")
                    if !library.scanStatus.isEmpty {
                        Text(library.scanStatus)
                            .accessibilityLabel("Files check: \(library.scanStatus)")
                    }
                }
                Section("Library") {
                    ForEach(Array(library.items.prefix(libraryShown))) { item in
                        if item.isFolder {
                            NavigationLink(item.name) {
                                FolderView(engine: engine, library: library, folder: item.url)
                            }
                            .accessibilityLabel("Folder \(item.name)")
                        } else {
                            FileRow(engine: engine, library: library, url: item.url,
                                    previewQueue: libraryPreviewQueue)
                        }
                    }
                    if library.items.count > libraryShown {
                        Button("Show more files. Showing \(libraryShown) of \(library.items.count)") {
                            libraryShown += 500
                        }
                    }
                }
            }
            .navigationTitle("AudiFun")
            .onChange(of: scenePhase) { phase in
                if phase == .active { library.rescanFromFiles() }
            }
            // UIKit picker, not SwiftUI fileImporter: a folder-only
            // fileImporter left Open greyed out inside folders on
            // device (and as a LiveContainer guest). A multi-select
            // .item picker lets Charlie tick files AND folders with
            // Select mode circles, then Open.
            .sheet(item: $importerMode) { mode in
                DocumentPicker(mode: mode) { urls in
                    importerMode = nil
                    let finish: ([URL]) -> Void = { destinations in
                        if let sf = findSoundfont(in: destinations) {
                            engine.setSoundfont(sf)
                        }
                    }
                    if mode == .besideFile, let first = urls.first {
                        library.importBesideFileAsync(first, completion: finish)
                    } else {
                        library.importFilesAsync(urls, completion: finish)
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
                library.importFilesAsync([url]) { destinations in
                    if let sf = findSoundfont(in: destinations) {
                        engine.setSoundfont(sf)
                    } else if !library.isDirectory(url), kind(of: url) != .archive,
                              let first = destinations.first {
                        engine.play(first)
                    }
                }
            }
        }
    }

    var libraryPreviewQueue: [URL] {
        library.items.filter { !$0.isFolder && [.audio, .ogg, .midi].contains(kind(of: $0.url)) }.map(\.url)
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
    @Environment(\.scenePhase) var scenePhase
    @ObservedObject var engine: PlayerEngine
    @ObservedObject var library: Library
    let folder: URL
    // Cached + paginated: a folder with thousands of sounds used to
    // re-list, re-sort and build every row (each recomputing its
    // preview queue over all siblings) on every view update, which
    // could hang or crash the LiveContainer guest. Now the listing
    // is read once per appearance/foreground and rows render in
    // pages of 200, with a Show more button.
    @State var items: [LibraryItem] = []
    @State var shown = 200
    @State var loaded = false

    var previewQueue: [URL] {
        items.filter { !$0.isFolder && [.audio, .ogg, .midi].contains(kind(of: $0.url)) }.map(\.url)
    }

    var body: some View {
        List {
            if !loaded {
                Text("Loading folder…")
                    .accessibilityLabel("Loading folder \(folder.lastPathComponent)")
            }
            ForEach(Array(items.prefix(shown))) { item in
                if item.isFolder {
                    NavigationLink(item.name) {
                        FolderView(engine: engine, library: library, folder: item.url)
                    }
                    .accessibilityLabel("Folder \(item.name)")
                } else {
                    FileRow(engine: engine, library: library, url: item.url,
                            previewQueue: previewQueue)
                }
            }
            if items.count > shown {
                Button("Show more files. Showing \(shown) of \(items.count)") {
                    shown += 500
                }
                .accessibilityHint("Shows the next 500 files in this folder")
            }
            if loaded && !items.isEmpty {
                Text("\(items.count) items in \(folder.lastPathComponent)")
                    .font(.caption)
            }
        }
        .navigationTitle(folder.lastPathComponent)
        .onAppear { load() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { load() }
        }
    }

    func load() {
        let target = folder
        DispatchQueue.global(qos: .userInitiated).async {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: target, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            let mapped = urls.map { u in
                LibraryItem(url: u, isFolder: (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
            }.sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
            DispatchQueue.main.async {
                items = mapped
                loaded = true
            }
        }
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
    var previewQueue: [URL] = []
    @State var showingDetail = false
    @State var showingQuickLook = false

    var isPreviewing: Bool { engine.previewURL == url && engine.isPlaying }
    var canPreview: Bool { [.audio, .ogg, .midi].contains(kind(of: url)) }
    var queue: [URL] { previewQueue.contains(url) ? previewQueue : [url] }

    var body: some View {
        HStack {
            Button(url.lastPathComponent) { activate() }
                .accessibilityLabel("\(url.lastPathComponent), \(FilePreview.kindDescription(url))")
                .accessibilityHint(hint)
            Spacer()
            if canPreview {
                Button {
                    engine.togglePreview(url, queue: queue)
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
                    engine.togglePreview(url, queue: queue)
                }
            }
            Button("File details") { showingDetail = true }
            Button("Quick Look preview") { showingQuickLook = true }
            if kind(of: url) == .archive {
                Button("Extract zip archive") {
                    library.extractArchiveAsync(url)
                }
            }
        }
        .contextMenu {
            Button("Play") { activate() }
            if canPreview {
                Button(isPreviewing ? "Stop preview" : "Preview snippet") {
                    engine.togglePreview(url, queue: queue)
                }
            }
            Button("File details") { showingDetail = true }
            Button("Quick Look preview") { showingQuickLook = true }
            if kind(of: url) == .archive {
                Button("Extract zip archive") {
                    library.extractArchiveAsync(url)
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
            library.extractArchiveAsync(url)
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
                            library.extractArchiveAsync(url)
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
