//// 
// Created for Scrubber on 12/16/26
// 

import AVFoundation

/// Basic details about the track loaded in the waveform view, used to add it to the library.
nonisolated struct TrackMetadata: Equatable, Sendable {
    var title: String
    var artist: String
    var album: String = ""
    var genre: String = ""
    var duration: TimeInterval
    /// Detected from the audio by `SpectrumAnalyzer`, not read from tags.
    var key: MusicalKey? = nil
    /// Detected from the audio by `TempoEstimator`, in beats per minute.
    var bpm: Double? = nil
    /// A bookmark to the audio file, when there is one. Saved with the track for exporting.
    var sourceBookmark: Data? = nil

    /// Details from a file name like "Artist - Title (Mix).wav". Names without " - " become the title.
    static func fromFileName(_ fileName: String, duration: TimeInterval) -> TrackMetadata {
        let name = (fileName as NSString).deletingPathExtension
        let parts = name.components(separatedBy: " - ")
        if parts.count >= 2 {
            let artist = parts[0].trimmingCharacters(in: .whitespaces)
            let title = parts.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespaces)
            return TrackMetadata(title: title, artist: artist, duration: duration)
        }
        return TrackMetadata(title: name, artist: "", duration: duration)
    }
    
    /// Reads the file's tags, falling back to its file name for anything missing.
    /// WAV files often have no tags, so the file name matters there.
    static func load(from url: URL, duration: TimeInterval) async -> TrackMetadata {
        var result = fromFileName(url.lastPathComponent, duration: duration)
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.metadata), !items.isEmpty else { return result }
        
        if let title = await firstString(in: items, identifiers: [.commonIdentifierTitle, .id3MetadataTitleDescription]) {
            result.title = title
        }
        if let artist = await firstString(in: items, identifiers: [.commonIdentifierArtist, .id3MetadataLeadPerformer]) {
            result.artist = artist
        }
        if let album = await firstString(in: items, identifiers: [.commonIdentifierAlbumName, .id3MetadataAlbumTitle]) {
            result.album = album
        }
        if let genre = await firstString(in: items, identifiers: [.iTunesMetadataUserGenre, .id3MetadataContentType, .quickTimeMetadataGenre]) {
            result.genre = genre
        }
        return result
    }
    
    /// The first non-empty string value among `items` with any of `identifiers`.
    private static func firstString(in items: [AVMetadataItem], identifiers: [AVMetadataIdentifier]) async -> String? {
        for identifier in identifiers {
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier) {
                if let value = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespaces),
                   !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }
}
