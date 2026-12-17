////
// Created for Scrubber on 12/17/26
//
// Clones a rekordbox USB into the collection: its songs are copied into the app's Documents
// (Imported/Contents/…, mirroring the drive) and added as tracks, and its playlists are added
// as playlists. Songs already in the collection (same title and artist) aren't copied again,
// unless the collection's copy has no working file, in which case it's linked to the import.

import Foundation
import SwiftData

nonisolated struct USBImportResult: Sendable {
    /// Tracks new to the collection.
    var addedTracks = 0
    /// Tracks already in the collection that had no file and now point at the imported one.
    var relinkedTracks = 0
    /// Tracks already in the collection with a working file; left as they were.
    var existingTracks = 0
    var createdPlaylists = 0
    /// Playlists with the same name that already existed and had songs added.
    var updatedPlaylists = 0
    /// One line per song that couldn't be imported.
    var skipped: [String] = []
}

@MainActor
enum USBImporter {
    /// Where imported songs are kept. In Documents so they show in the Files app and Finder.
    nonisolated static var defaultStorage: URL {
        URL.documentsDirectory.appending(path: "Imported", directoryHint: .isDirectory)
    }

    /// Imports the songs in `playlistIDs` (and every other song on the drive if
    /// `includeAllTracks`), and those playlists, from the drive at `root`.
    static func importLibrary(_ library: USBLibrary,
                              playlistIDs: Set<Int>,
                              includeAllTracks: Bool,
                              from root: URL,
                              into context: ModelContext,
                              storage: URL = defaultStorage,
                              progress: @escaping @MainActor @Sendable (ExportProgress) -> Void) async throws -> USBImportResult {
        var result = USBImportResult()
        let tracksByID = Dictionary(library.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let playlists = library.playlists.filter { playlistIDs.contains($0.id) }

        // Every wanted track once, playlists first so they're imported in a familiar order.
        var wanted: [USBTrack] = []
        var seen = Set<Int>()
        for id in playlists.flatMap(\.trackIDs) + (includeAllTracks ? library.tracks.map(\.id) : []) {
            if let track = tracksByID[id], seen.insert(id).inserted {
                wanted.append(track)
            }
        }

        // Match against the collection the way the rest of the app does: same title and artist.
        let collection = try context.fetch(FetchDescriptor<BrowserTrack>())
        var byName: [String: BrowserTrack] = [:]
        for track in collection where byName[matchKey(track.title, track.artist)] == nil {
            byName[matchKey(track.title, track.artist)] = track
        }

        var needsFile: [USBTrack] = []
        for track in wanted {
            if let existing = byName[matchKey(track.title, track.artist)],
               SourceFileStatus.check(existing.sourceBookmark) == .available {
                continue
            }
            needsFile.append(track)
        }

        let copied = try await copyFiles(needsFile, from: root, to: storage, progress: progress)
        progress(ExportProgress(fraction: 0.98, message: "Adding to the collection"))

        // Tracks: the collection's track for each wanted USB track that made it.
        var imported: [Int: BrowserTrack] = [:]
        for track in wanted {
            let name = matchKey(track.title, track.artist)
            switch copied[track.id] {
            case nil:
                // Already in the collection with a working file.
                if let existing = byName[name] {
                    imported[track.id] = existing
                    result.existingTracks += 1
                }
            case .failure(let reason):
                result.skipped.append("\(label(track)): \(reason.message)")
                // Still usable in playlists if the collection has it, just without a file.
                if let existing = byName[name] { imported[track.id] = existing }
            case .success(let bookmark):
                if let existing = byName[name] {
                    existing.sourceBookmark = bookmark
                    imported[track.id] = existing
                    result.relinkedTracks += 1
                } else {
                    let new = BrowserTrack(title: track.title, artist: track.artist, album: track.album,
                                           genre: track.genre, bpm: track.bpm, duration: track.duration,
                                           key: MusicalKey(rekordboxName: track.key)?.camelot ?? "")
                    new.sourceBookmark = bookmark
                    context.insert(new)
                    byName[name] = new
                    imported[track.id] = new
                    result.addedTracks += 1
                }
            }
        }

        // Playlists: add to one with the same name, or create it.
        let existingPlaylists = try context.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.createdAt)]))
        for usbPlaylist in playlists {
            let tracks = usbPlaylist.trackIDs.compactMap { imported[$0] }
            if let playlist = existingPlaylists.first(where: { $0.name == usbPlaylist.name }) {
                // Re-importing shouldn't double up songs that are already there.
                let missing = tracks.filter { !playlist.contains($0) }
                guard !missing.isEmpty else { continue }
                missing.forEach { playlist.append($0) }
                result.updatedPlaylists += 1
            } else {
                let repeats = Set(tracks.map(\.id)).count < tracks.count
                let playlist = Playlist(name: usbPlaylist.name, allowsDuplicates: repeats)
                context.insert(playlist)
                tracks.forEach { playlist.append($0) }
                result.createdPlaylists += 1
            }
        }

        try context.save()
        progress(ExportProgress(fraction: 1, message: "Done"))
        return result
    }

    private static func matchKey(_ title: String, _ artist: String) -> String {
        "\(title)\u{1F}\(artist)"
    }

    nonisolated private static func label(_ track: USBTrack) -> String {
        track.artist.isEmpty ? track.title : "\(track.artist) – \(track.title)"
    }

    // MARK: - Copying

    struct CopyFailure: Error, Sendable {
        let message: String
    }

    /// Copies each track's file from the drive into `storage`, keeping the drive's folder
    /// layout, and bookmarks the copy. A file that's already there with the same size is reused.
    @concurrent
    nonisolated static func copyFiles(_ tracks: [USBTrack], from root: URL, to storage: URL,
                                      progress: @escaping @MainActor @Sendable (ExportProgress) -> Void)
        async throws -> [Int: Result<Data, CopyFailure>] {
        let isScoped = root.startAccessingSecurityScopedResource()
        defer { if isScoped { root.stopAccessingSecurityScopedResource() } }
        let fileManager = FileManager.default
        var results: [Int: Result<Data, CopyFailure>] = [:]

        for (index, track) in tracks.enumerated() {
            try Task.checkCancellation()
            await progress(ExportProgress(fraction: Double(index) / Double(max(tracks.count, 1)) * 0.95,
                                          message: "Copying \(label(track))"))
            guard let relative = safeRelativePath(track.path) else {
                results[track.id] = .failure(CopyFailure(message: "the library doesn't say where its file is"))
                continue
            }
            let source = root.appending(path: relative)
            let destination = storage.appending(path: relative)
            do {
                guard fileManager.fileExists(atPath: source.path(percentEncoded: false)) else {
                    throw CopyFailure(message: "its file isn't on the drive")
                }
                let sourceSize = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
                let existingSize = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
                if existingSize == nil || existingSize != sourceSize {
                    try fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
                    if existingSize != nil { try fileManager.removeItem(at: destination) }
                    try fileManager.copyItem(at: source, to: destination)
                }
                results[track.id] = .success(try destination.bookmarkData())
            } catch let failure as CopyFailure {
                results[track.id] = .failure(failure)
            } catch {
                results[track.id] = .failure(CopyFailure(message: error.localizedDescription))
            }
        }
        return results
    }

    /// The drive's path for a file ("/Contents/A/B/x.mp3") made safe to append to a folder:
    /// `nil` if it's empty or tries to climb out with "..".
    nonisolated static func safeRelativePath(_ path: String) -> String? {
        let components = path.split(separator: "/").filter { $0 != "." }
        guard !components.isEmpty, !components.contains("..") else { return nil }
        return components.joined(separator: "/")
    }
}
