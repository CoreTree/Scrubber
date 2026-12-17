//// 
// Created for Scrubber on 12/16/26
// 

import Foundation
import SwiftData

/// A track in the user's collection, persisted with SwiftData.
@Model
final class BrowserTrack {
    var id: UUID = UUID()
    var title: String
    var artist: String
    var album: String
    var genre: String
    var bpm: Double
    var duration: TimeInterval
    var key: String
    /// A bookmark to the track's audio file, so it can be copied when exporting.
    /// `nil` for tracks added before this was recorded, until the file is loaded again.
    var sourceBookmark: Data? = nil
    /// Every playlist slot holding this track. Deleting the track removes it from those playlists.
    @Relationship(deleteRule: .cascade, inverse: \PlaylistEntry.track)
    var playlistEntries: [PlaylistEntry] = []

    init(title: String,
         artist: String,
         album: String = "",
         genre: String = "",
         bpm: Double,
         duration: TimeInterval,
         key: String = "") {
        self.title = title
        self.artist = artist
        self.album = album
        self.genre = genre
        self.bpm = bpm
        self.duration = duration
        self.key = key
    }
}

extension BrowserTrack {
    /// Placeholder data for previews.
    static func makeSamples() -> [BrowserTrack] {
        [
            BrowserTrack(title: "Night Shift (Original Mix)", artist: "Example Artist", album: "Night Shift", genre: "Dubstep", bpm: 140, duration: 213, key: "4A"),
            BrowserTrack(title: "Low End Theory", artist: "Sample Producer", genre: "Bass", bpm: 150, duration: 185, key: "8A"),
            BrowserTrack(title: "Glass Floors (VIP)", artist: "Placeholder, Demo Act", album: "Glass Floors", genre: "Dubstep", bpm: 145, duration: 242, key: "11B"),
            BrowserTrack(title: "Slow Motion", artist: "Test Signal", bpm: 128, duration: 197, key: "2A"),
            BrowserTrack(title: "Afterhours (Extended Mix)", artist: "Example Artist", album: "Afterhours EP", genre: "House", bpm: 124, duration: 362, key: "6B"),
            BrowserTrack(title: "Static Bloom", artist: "Demo Act", genre: "Dance / Pop", bpm: 174, duration: 168, key: "9A"),
        ]
    }
    
    /// An in-memory container filled with sample tracks, for SwiftUI previews only.
    @MainActor
    static func previewContainer() -> ModelContainer {
        // Previews can't recover from a failed container, so crashing here is acceptable.
        let container = try! ModelContainer(
            for: BrowserTrack.self, CollectionPreferences.self, Playlist.self, PlaylistEntry.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        for track in makeSamples() {
            container.mainContext.insert(track)
        }
        return container
    }
}
