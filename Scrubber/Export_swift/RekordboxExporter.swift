////
// Created for Scrubber on 12/17/26
//
// Exports playlists to a Pioneer / rekordbox USB layout:
//
//   {root}/Contents/{artist}/{album}/{file, ≤ 48 characters}
//   {root}/PIONEER/rekordbox/export.pdb, exportExt.pdb, exportLibrary.db, exportSyncCore.db, RBFLTR.DAT
//   {root}/PIONEER/USBANLZ/Pxxx/xxxxxxxx/ANLZ0000.DAT / .EXT / .2EX
//   {root}/PIONEER/DEVSETTING.DAT, DJMMYSETTING.DAT, MYSETTING.DAT, MYSETTING2.DAT, djprofile.nxs
//   {root}/PIONEER/extracted/gcred.dat

import AVFoundation
import Foundation

/// A collection track, copied out of SwiftData so the export can run off the main actor.
nonisolated struct ExportTrack: Sendable {
    let id: UUID
    let title: String
    let artist: String
    let album: String
    let genre: String
    let bpm: Double
    let duration: Double
    /// Camelot code, e.g. "7A", or "".
    let key: String
    let sourceBookmark: Data?
}

nonisolated struct ExportPlaylist: Sendable {
    let name: String
    /// In playlist order; may repeat.
    let trackIDs: [UUID]
}

nonisolated struct ExportProgress: Sendable {
    let fraction: Double
    let message: String
}

nonisolated struct ExportResult: Sendable {
    let root: URL
    let exportedTracks: Int
    let playlists: Int
    /// Tracks that couldn't be exported, with the reason.
    let skipped: [String]
    /// Anything else worth knowing, e.g. settings files that aren't bundled.
    let warnings: [String]
    /// New bookmarks for tracks whose saved one was stale (e.g. the file moved), to save back.
    let refreshedBookmarks: [UUID: Data]
}

/// Whether a track's audio file can be found, checked before exporting.
nonisolated enum SourceFileStatus: Equatable, Sendable {
    case available
    /// The track was added before source files were remembered.
    case notLinked
    /// The file was deleted, renamed beyond recognition, or is on a drive that isn't connected.
    case missing

    /// Resolves `bookmark` and checks the file is there.
    static func check(_ bookmark: Data?) -> SourceFileStatus {
        guard let bookmark else { return .notLinked }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else { return .missing }
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.isReadableFile(atPath: url.path(percentEncoded: false)) ? .available : .missing
    }
}

nonisolated enum RekordboxExporterError: LocalizedError {
    case noAccess(URL, Error)
    /// Every track failed; the reasons, one per track.
    case nothingToExport([String])

    var errorDescription: String? {
        switch self {
        case .noAccess(let url, let error):
            "Couldn't write to \(url.path(percentEncoded: false)): \(error.localizedDescription) Try choosing the folder instead."
        case .nothingToExport(let reasons):
            (["None of the selected playlists' songs could be exported."] + reasons.prefix(3)).joined(separator: "\n")
        }
    }
}

nonisolated enum RekordboxExporter {
    /// Longest song file name, including the period and extension.
    static let maxFileNameLength = 48

    /// The name players show for a USB exported to `root`: the drive's volume label when `root`
    /// is the top of a drive, otherwise the folder's name.
    static func suggestedDeviceName(for root: URL) -> String {
        let isScoped = root.startAccessingSecurityScopedResource()
        defer { if isScoped { root.stopAccessingSecurityScopedResource() } }
        // On iOS a USB drive's folder is named after its volume UUID, so prefer the label.
        if let values = try? root.resourceValues(forKeys: [.volumeNameKey, .volumeURLKey]),
           let volumeName = values.volumeName, !volumeName.isEmpty,
           let volumeURL = values.volume,
           folderPath(volumeURL) == folderPath(root) {
            return volumeName
        }
        return root.lastPathComponent
    }

    /// `url`'s path without symlinks or a trailing slash, for comparing folders.
    private static func folderPath(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Exports `playlists` (and only their tracks) to `root`.
    /// - Parameter deviceName: The name players show for the USB. Blank uses `suggestedDeviceName(for:)`.
    @concurrent
    static func export(playlists: [ExportPlaylist],
                       tracks: [ExportTrack],
                       to root: URL,
                       deviceName: String = "",
                       progress: @escaping @MainActor @Sendable (ExportProgress) -> Void) async throws -> ExportResult {
        let isScoped = root.startAccessingSecurityScopedResource()
        defer { if isScoped { root.stopAccessingSecurityScopedResource() } }

        let fileManager = FileManager.default
        let pioneer = root.appending(path: "PIONEER/rekordbox", directoryHint: .isDirectory)
        do {
            try fileManager.createDirectory(at: pioneer, withIntermediateDirectories: true)
        } catch {
            throw RekordboxExporterError.noAccess(root, error)
        }

        // Each track once, in first-playlist order, numbered from 1.
        let tracksByID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var order: [UUID] = []
        var seen = Set<UUID>()
        for playlist in playlists {
            for id in playlist.trackIDs where tracksByID[id] != nil && seen.insert(id).inserted {
                order.append(id)
            }
        }

        var library = RekordboxLibrary.new()
        let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        library.properties.deviceName = trimmedName.isEmpty ? suggestedDeviceName(for: root) : trimmedName
        var rekordboxIDs: [UUID: Int] = [:]
        var usedPaths = Set<String>()
        var skipped: [String] = []
        var refreshedBookmarks: [UUID: Data] = [:]

        for (index, id) in order.enumerated() {
            try Task.checkCancellation()
            guard let track = tracksByID[id] else { continue }
            let label = track.artist.isEmpty ? track.title : "\(track.artist) – \(track.title)"
            await progress(ExportProgress(fraction: Double(index) / Double(max(order.count, 1)) * 0.95,
                                          message: "Exporting \(label)"))
            do {
                let rekordboxID = rekordboxIDs.count + 1
                let (exported, refreshed) = try await exportTrack(track, id: rekordboxID, root: root, usedPaths: &usedPaths)
                library.tracks.append(exported)
                refreshedBookmarks[id] = refreshed
                rekordboxIDs[id] = rekordboxID
            } catch {
                skipped.append("\(label): \(error.localizedDescription)")
            }
        }
        guard !library.tracks.isEmpty else {
            throw RekordboxExporterError.nothingToExport(skipped)
        }

        library.playlists = playlists.enumerated().map { index, playlist in
            RekordboxPlaylist(id: index + 1, name: playlist.name, sequence: index,
                              trackIds: playlist.trackIDs.compactMap { rekordboxIDs[$0] })
        }

        await progress(ExportProgress(fraction: 0.96, message: "Writing rekordbox database"))
        try PDBWriter.exportPDB(library).write(to: pioneer.appending(path: "export.pdb"), options: .atomic)
        try PDBWriter.exportExtPDB(library).write(to: pioneer.appending(path: "exportExt.pdb"), options: .atomic)
        try OneLibraryWriter.write(library, to: pioneer.appending(path: "exportLibrary.db"))
        // exportSyncCore.db is a second OneLibrary database with the same schema and contents.
        try OneLibraryWriter.write(library, to: pioneer.appending(path: "exportSyncCore.db"))

        await progress(ExportProgress(fraction: 0.99, message: "Writing settings"))
        try PioneerSettingsWriter.write(toExportRoot: root)
        try DJProfile().write(toExportRoot: root)
        try PlayerFilter().write(toExportRoot: root)
        var warnings: [String] = []
        if let credential = GCredFile.bundled() {
            try credential.write(toExportRoot: root)
        } else {
            warnings.append("PIONEER/extracted/gcred.dat wasn't written: Export_swift/Private/gcred.dat isn't in this build.")
        }

        await progress(ExportProgress(fraction: 1, message: "Done"))
        return ExportResult(root: root, exportedTracks: library.tracks.count, playlists: playlists.count,
                            skipped: skipped, warnings: warnings, refreshedBookmarks: refreshedBookmarks)
    }

    // MARK: - Tracks

    private enum TrackError: LocalizedError {
        case noSourceFile
        case sourceMissing
        case unsupportedType(String)

        var errorDescription: String? {
            switch self {
            case .noSourceFile: "The audio file isn't linked. Use Locate… in the export sheet, or load the song in the waveform view."
            case .sourceMissing: "The audio file can't be found. Use Locate… in the export sheet to point to it."
            case .unsupportedType(let ext): "rekordbox can't play .\(ext) files."
            }
        }
    }

    /// Copies one track's audio from where it was added from, writes its analysis files, and
    /// describes it for the databases. Also returns a fresh bookmark if the saved one was stale.
    private static func exportTrack(_ track: ExportTrack, id: Int, root: URL,
                                    usedPaths: inout Set<String>) async throws -> (RekordboxTrack, Data?) {
        guard let bookmark = track.sourceBookmark else { throw TrackError.noSourceFile }
        var isStale = false
        guard let source = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else {
            throw TrackError.sourceMissing
        }
        let isScoped = source.startAccessingSecurityScopedResource()
        defer { if isScoped { source.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: source.path(percentEncoded: false)) else {
            throw TrackError.sourceMissing
        }
        // Made while access is held, so the new bookmark keeps permission to read the file.
        let refreshedBookmark = isStale ? try? source.bookmarkData() : nil

        let ext = source.pathExtension
        guard let fileType = RekordboxFileType(fileExtension: ext) else { throw TrackError.unsupportedType(ext) }

        // Contents/{artist}/{album}/{name}
        let artistFolder = sanitized(track.artist, fallback: "UnknownArtist")
        let albumFolder = sanitized(track.album, fallback: "UnknownAlbum")
        let fileName = uniqueFileName(for: source, in: "\(artistFolder)/\(albumFolder)", usedPaths: &usedPaths)
        let drivePath = "/Contents/\(artistFolder)/\(albumFolder)/\(fileName)"
        let destination = root.appending(path: String(drivePath.dropFirst()))
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.removeItem(at: destination)
        try fileManager.copyItem(at: source, to: destination)

        // File details.
        let audio = try AVAudioFile(forReading: source)
        let sampleRate = audio.fileFormat.sampleRate
        let channels = Int(audio.fileFormat.channelCount)
        let bitDepth = audio.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int ?? 0
        let fileSize = (try? fileManager.attributesOfItem(atPath: destination.path(percentEncoded: false))[.size] as? Int) ?? 0
        let duration = sampleRate > 0 ? Double(audio.length) / sampleRate : track.duration
        let isPCM = fileType == .wav || fileType == .aiff
        let bitrate = isPCM && bitDepth > 0
            ? Int(sampleRate) * bitDepth * channels / 1000
            : (duration > 0 ? Int((Double(fileSize) * 8 / duration / 1000).rounded()) : 0)

        // Waveforms, beat grid and key come from the app's own analysis.
        let analysis = try await SpectrumAnalyzer.analyze(url: source)
        let bpm = track.bpm > 0 ? track.bpm : (analysis.bpm ?? 0)
        let key = MusicalKey(camelot: track.key) ?? analysis.key

        var result = RekordboxTrack(id: id)
        result.title = track.title
        result.artist = track.artist
        result.album = track.album
        result.genre = track.genre
        result.key = key?.rekordboxName ?? ""
        result.bpm = (bpm * 100).rounded() / 100
        result.duration = Int(duration.rounded())
        result.filePath = drivePath
        result.filename = fileName
        result.fileSize = fileSize
        result.fileType = fileType
        result.bitrate = bitrate
        result.bitDepth = bitDepth
        result.sampleRate = Int(sampleRate)
        result.analyzePath = RekordboxLibrary.autoAnalyzePath(trackId: id)

        let files = AnlzWriter.newAnalysis(trackPath: drivePath, bpm: result.bpm, duration: duration,
                                           waveform: waveform(from: analysis))
        let anlzDAT = root.appending(path: String(result.analyzePath.dropFirst()))
        let anlzFolder = anlzDAT.deletingLastPathComponent()
        try fileManager.createDirectory(at: anlzFolder, withIntermediateDirectories: true)
        for (suffix, data) in files {
            try data.write(to: anlzFolder.appending(path: "ANLZ0000.\(suffix)"), options: .atomic)
        }
        return (result, refreshedBookmark)
    }

    /// The analysis as 0...1 waveform columns. Each band is scaled so its 99th percentile is full height.
    static func waveform(from analysis: SpectrumAnalysis) -> AnlzWaveform? {
        guard !analysis.slices.isEmpty else { return nil }
        func normalised(_ values: [Float]) -> [Double] {
            let sorted = values.filter { $0 > 0 }.sorted()
            guard !sorted.isEmpty else { return values.map { _ in 0 } }
            let reference = Double(sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.99))])
            return values.map { min(1, Double($0) / max(reference, .leastNonzeroMagnitude)) }
        }
        return AnlzWaveform(peak: normalised(analysis.slices.map(\.level)),
                            low: normalised(analysis.slices.map(\.low)),
                            mid: normalised(analysis.slices.map(\.mid)),
                            high: normalised(analysis.slices.map(\.high)),
                            rate: Int(SpectrumAnalyzer.columnsPerSecond))
    }

    // MARK: - File names

    /// Safe on FAT32/exFAT: reserved characters become "_", as does a trailing period
    /// (like rekordbox, which writes the album "A.F.B.1." as the folder "A.F.B.1_").
    static func sanitized(_ name: String, fallback: String) -> String {
        let reserved = Set("\\/:*?\"<>|")
        var cleaned = String(name.map { reserved.contains($0) || $0.isASCII && ($0.asciiValue ?? 32) < 32 ? "_" : $0 })
            .trimmingCharacters(in: .whitespaces)
        if cleaned.hasSuffix(".") {
            cleaned = String(cleaned.dropLast()) + "_"
        }
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// The source file's name, shortened to `maxFileNameLength` characters (extension included)
    /// and made unique within `folder`. FAT is case-insensitive, so uniqueness is too.
    static func uniqueFileName(for source: URL, in folder: String, usedPaths: inout Set<String>) -> String {
        let ext = source.pathExtension
        let stem = sanitized(source.deletingPathExtension().lastPathComponent, fallback: "Track")
        for attempt in 1... {
            let suffix = attempt == 1 ? "" : " (\(attempt))"
            let room = max(1, maxFileNameLength - (ext.isEmpty ? 0 : ext.count + 1) - suffix.count)
            let shortStem = String(stem.prefix(room)).trimmingCharacters(in: .whitespaces)
            let name = shortStem + suffix + (ext.isEmpty ? "" : ".\(ext)")
            if usedPaths.insert("\(folder)/\(name)".lowercased()).inserted {
                return name
            }
        }
        return stem
    }
}

nonisolated extension MusicalKey {
    /// The key as rekordbox writes it, e.g. "Dm", "Ebm", "F#".
    var rekordboxName: String {
        let names = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        return names[tonic] + (isMinor ? "m" : "")
    }

    /// Parses a key as rekordbox (or another DJ app) may have written it: "Dm", "F#", "Ebm",
    /// "A♭ minor", "C maj", or a Camelot code like "7A". `nil` for anything else.
    init?(rekordboxName: String) {
        let text = rekordboxName.trimmingCharacters(in: .whitespaces)
        if let camelot = MusicalKey(camelot: text) {
            self = camelot
            return
        }
        let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        guard let first = text.first.map({ Character($0.uppercased()) }), var tonic = letters[first] else { return nil }
        var rest = Substring(text.dropFirst())
        if let accidental = rest.first, "#♯b♭".contains(accidental) {
            tonic += "#♯".contains(accidental) ? 1 : -1
            rest = rest.dropFirst()
        }
        let quality = rest.trimmingCharacters(in: .whitespaces).lowercased()
        switch quality {
        case "", "maj", "major": self.init(tonic: tonic, isMinor: false)
        case "m", "min", "minor": self.init(tonic: tonic, isMinor: true)
        default: return nil
        }
    }
}
