import Foundation
import UIKit

/// Thread-safe cancellation flag for import work running off the main thread.
final class ImportCancelFlag {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
    func reset() { lock.lock(); value = false; lock.unlock() }
}

private struct ImportJob {
    var source: URL
    var destination: URL
    var isArchive: Bool
    var size: Int64
}

/// Async, chunked, cancellable import with visible + spoken progress,
/// per-file errors that never abort the whole job, a persistent log and
/// copyable diagnostics. Replaces the old synchronous copyItem import,
/// which froze the UI, gave no progress, failed all-or-nothing on
/// folders, and loaded whole zips into memory.
extension Library {

    func cancelImport() {
        importCancelFlag.cancel()
        logImport("Cancel requested by user")
        announceImport("Cancelling import")
    }

    func logImport(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(message)"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.importLog.append(line)
            if self.importLog.count > 400 { self.importLog.removeFirst(self.importLog.count - 400) }
            let logURL = self.folder.appendingPathComponent("import-log.txt")
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                handle.write(Data((line + "\n").utf8))
                try? handle.close()
            } else {
                try? (line + "\n").write(to: logURL, atomically: true, encoding: .utf8)
            }
        }
    }

    func announceImport(_ message: String) {
        DispatchQueue.main.async {
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    func diagnosticsText() -> String {
        let fm = FileManager.default
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? nil
        var lines = [
            "AudiFun import diagnostics",
            "Version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")",
            "Documents: \(folder.path)",
            "UIFileSharingEnabled: \(Bundle.main.infoDictionary?["UIFileSharingEnabled"] as? Bool ?? false)",
            "LSSupportsOpeningDocumentsInPlace: \(Bundle.main.infoDictionary?["LSSupportsOpeningDocumentsInPlace"] as? Bool ?? false)",
            "Free space: \(free.map { "\($0 / 1_000_000) MB" } ?? "unknown")",
            "Import running: \(importRunning), progress: \(importProgressText)",
            "Last status: \(importStatus)",
            "Library contents:",
        ]
        for item in items {
            lines.append("- \(item.name)\(item.isFolder ? "/" : "")")
        }
        lines.append("Import log (latest last):")
        lines.append(contentsOf: importLog.suffix(120))
        _ = fm
        return lines.joined(separator: "\n")
    }

    func copyDiagnostics() {
        UIPasteboard.general.string = diagnosticsText()
        announceImport("Import diagnostics copied. Paste them to Charlotte.")
        importStatus = "Diagnostics copied to clipboard."
    }

    /// Main entry point. Completion runs on the main queue with the
    /// destinations that were successfully imported.
    func importFilesAsync(_ urls: [URL], completion: @escaping ([URL]) -> Void) {
        guard !importRunning else {
            announceImport("An import is already running. Cancel it first, or wait for it to finish.")
            completion([])
            return
        }
        importRunning = true
        importCancelFlag.reset()
        importProgressFraction = 0
        importProgressText = "Preparing import…"
        importCurrentFile = ""
        lastAnnouncedPercent = -1
        logImport("Import started: \(urls.map(\.lastPathComponent).joined(separator: ", "))")
        announceImport("Import started")

        // Hold security scope for the WHOLE async operation. Releasing
        // it when the picker returns is a classic silent-failure cause.
        let scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        let root = folder
        let cancelFlag = importCancelFlag

        Task.detached(priority: .userInitiated) { [weak self] in
            defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
            guard let self else { return }
            let result = self.runImport(urls: urls, root: root, cancelFlag: cancelFlag)
            DispatchQueue.main.async {
                self.importRunning = false
                self.importProgressFraction = result.cancelled ? self.importProgressFraction : 1
                self.importStatus = result.summary
                self.importProgressText = result.summary
                self.importCurrentFile = ""
                self.reload()
                self.announceImport(result.summary)
                completion(result.destinations)
            }
        }
    }

    func extractArchiveAsync(_ url: URL) {
        importFilesAsync([url]) { _ in }
    }

    // MARK: - Worker (background thread)

    private func runImport(urls: [URL], root: URL,
                           cancelFlag: ImportCancelFlag) -> (summary: String, destinations: [URL], cancelled: Bool) {
        let fm = FileManager.default
        var jobs: [ImportJob] = []
        var errors: [String] = []
        var destinations: [URL] = []

        // Scan phase: expand folders, count everything up front so
        // progress is honest.
        for url in urls {
            if cancelFlag.isCancelled { break }
            ensureDownloaded(url, cancelFlag: cancelFlag)
            if isDirectory(url) {
                let destRoot = uniqueDestination(root.appendingPathComponent("Imports")
                    .appendingPathComponent(url.lastPathComponent))
                destinations.append(destRoot)
                logImport("Scanning folder \(url.lastPathComponent)")
                var found = 0
                if let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                              options: [],
                                              errorHandler: { [weak self] badURL, error in
                                                  self?.logImport("Scan error \(badURL.lastPathComponent): \(error.localizedDescription)")
                                                  return true
                                              }) {
                    for case let child as URL in walker {
                        if cancelFlag.isCancelled { break }
                        if isDirectory(child) { continue }
                        if child.lastPathComponent == ".DS_Store" { continue }
                        let relative = child.path.dropFirst(url.path.count)
                        let dest = URL(fileURLWithPath: destRoot.path + String(relative))
                        let size = Int64((try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                        jobs.append(ImportJob(source: child, destination: dest,
                                              isArchive: false, size: size))
                        found += 1
                    }
                } else {
                    errors.append("Could not read folder \(url.lastPathComponent). iOS may not have granted access to its contents.")
                    logImport("ERROR: enumerator nil for \(url.path)")
                }
                logImport("Folder \(url.lastPathComponent): \(found) files found")
                if found == 0 {
                    errors.append("Folder \(url.lastPathComponent) appeared empty or unreadable to AudiFun.")
                }
            } else if kind(of: url) == .archive {
                let base = url.deletingPathExtension().lastPathComponent
                let dest = uniqueDestination(root.appendingPathComponent("Imports")
                    .appendingPathComponent(base))
                destinations.append(dest)
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                jobs.append(ImportJob(source: url, destination: dest, isArchive: true, size: size))
            } else {
                let destFolder: String
                switch kind(of: url) {
                case .midi: destFolder = "MIDI"
                case .soundfont: destFolder = "Soundfonts"
                default: destFolder = "Music"
                }
                let dest = uniqueDestination(root.appendingPathComponent(destFolder)
                    .appendingPathComponent(url.lastPathComponent))
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                jobs.append(ImportJob(source: url, destination: dest, isArchive: false, size: size))
                destinations.append(dest)
            }
        }

        let totalFiles = jobs.count
        let totalBytes = max(1, jobs.reduce(Int64(0)) { $0 + $1.size })
        logImport("Scan complete: \(totalFiles) items, \(totalBytes / 1_000_000) MB")

        // Free-space check, loudly.
        if let free = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? nil, free < totalBytes {
            let msg = "Not enough free space: import needs about \(totalBytes / 1_000_000) MB, only \(free / 1_000_000) MB free."
            logImport("ERROR: \(msg)")
            return (msg, [], false)
        }

        var doneFiles = 0
        var doneBytes: Int64 = 0
        var succeeded = 0
        var lastUIUpdate = Date.distantPast

        func reportProgress(current: String, force: Bool = false) {
            let now = Date()
            guard force || now.timeIntervalSince(lastUIUpdate) > 0.25 else { return }
            lastUIUpdate = now
            let fraction = min(1, Double(doneBytes) / Double(totalBytes))
            let percent = Int(fraction * 100)
            let text = "Importing: \(percent) percent, \(doneFiles) of \(totalFiles) files"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.importProgressFraction = fraction
                self.importProgressText = text
                self.importCurrentFile = current
                if percent >= self.lastAnnouncedPercent + 10 {
                    self.lastAnnouncedPercent = percent
                    self.announceImport("\(text). Current file \(current)")
                }
            }
        }

        for job in jobs {
            if cancelFlag.isCancelled { break }
            reportProgress(current: job.source.lastPathComponent, force: true)
            ensureDownloaded(job.source, cancelFlag: cancelFlag)
            do {
                if job.isArchive {
                    let result = try ZipExtractor.extract(
                        zipURL: job.source, to: job.destination,
                        progress: { entryDone, entryTotal, name in
                            reportProgress(current: "\(job.source.lastPathComponent): \(name) (\(entryDone) of \(entryTotal))")
                        },
                        cancelled: { cancelFlag.isCancelled })
                    succeeded += result.extracted.count
                    for skipped in result.skipped {
                        errors.append("Skipped in \(job.source.lastPathComponent): \(skipped)")
                        logImport("Zip skipped: \(skipped)")
                    }
                    logImport("Extracted \(result.extracted.count) files from \(job.source.lastPathComponent), \(result.skipped.count) skipped")
                    if result.extracted.isEmpty {
                        errors.append("Zip \(job.source.lastPathComponent) extracted no files. See import log.")
                    }
                } else {
                    try copyChunked(from: job.source, to: job.destination,
                                    cancelFlag: cancelFlag) { chunkBytes in
                        doneBytes += chunkBytes
                        reportProgress(current: job.source.lastPathComponent)
                    }
                    succeeded += 1
                }
            } catch {
                if cancelFlag.isCancelled { break }
                let msg = "\(job.source.lastPathComponent): \(error.localizedDescription)"
                errors.append(msg)
                logImport("ERROR: \(msg)")
                // Keep going: one bad file must not kill the import.
            }
            doneFiles += 1
            if job.isArchive { doneBytes += job.size }
            reportProgress(current: job.source.lastPathComponent, force: true)
        }

        let cancelled = cancelFlag.isCancelled
        var summary: String
        if cancelled {
            summary = "Import cancelled. \(succeeded) files imported before cancelling."
        } else if errors.isEmpty {
            summary = "Import finished. \(succeeded) files imported."
        } else {
            summary = "Import finished with \(errors.count) problems. \(succeeded) files imported. First problem: \(errors[0])"
        }
        logImport(summary)
        for e in errors.prefix(20) { logImport("Problem: \(e)") }
        // Only report destinations that actually exist.
        destinations = destinations.filter { fm.fileExists(atPath: $0.path) }
        return (summary, destinations, cancelled)
    }

    /// Streaming copy: 1 MB chunks, cancellable, progress per chunk,
    /// partial destination removed on failure/cancel.
    private func copyChunked(from source: URL, to destination: URL,
                             cancelFlag: ImportCancelFlag,
                             onChunk: (Int64) -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        let dest = fm.fileExists(atPath: destination.path) ? uniqueDestination(destination) : destination
        guard fm.createFile(atPath: dest.path, contents: nil) else {
            throw NSError(domain: "AudiFunImport", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create \(dest.lastPathComponent) in AudiFun storage"])
        }
        let reader = try FileHandle(forReadingFrom: source)
        let writer = try FileHandle(forWritingTo: dest)
        defer { try? reader.close(); try? writer.close() }
        do {
            while true {
                if cancelFlag.isCancelled {
                    throw NSError(domain: "AudiFunImport", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
                }
                let chunk = try reader.read(upToCount: 1 << 20) ?? Data()
                if chunk.isEmpty { break }
                try writer.write(contentsOf: chunk)
                onChunk(Int64(chunk.count))
            }
        } catch {
            try? writer.close()
            try? fm.removeItem(at: dest)
            throw error
        }
    }

    /// iCloud files may be placeholders. Ask iOS to download and wait,
    /// saying so, instead of failing mysteriously on copy.
    private func ensureDownloaded(_ url: URL, cancelFlag: ImportCancelFlag) {
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey,
                                                              .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true,
              values.ubiquitousItemDownloadingStatus != .current else { return }
        logImport("Downloading from iCloud: \(url.lastPathComponent)")
        announceImport("Downloading \(url.lastPathComponent) from iCloud")
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline, !cancelFlag.isCancelled {
            let status = (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                .ubiquitousItemDownloadingStatus) ?? nil
            if status == .current { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        logImport("iCloud download did not finish for \(url.lastPathComponent); trying anyway")
    }
}
