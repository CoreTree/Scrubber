////
// Created for Scrubber on 12/17/26
//
// Launch arguments used by the UI tests to start from a known state. Debug builds only.

import SwiftData

enum UITestSupport {
    /// Start with an empty in-memory store holding one playlist of songs that have no source
    /// file, as if they were added before files were remembered.
    static let unlinkedSongsArgument = "-UITestUnlinkedSongs"

    static let playlistName = "UI Test Playlist"
    static let songTitles = ["Bird Phone", "Night Shift"]

    /// The container to use instead of the on-disk store, or `nil` for a normal launch.
    @MainActor
    static func container() -> ModelContainer? {
        #if DEBUG
        guard CommandLine.arguments.contains(unlinkedSongsArgument) else { return nil }
        // A failure here only affects UI test runs, where crashing is the clearest signal.
        let container = try! ModelContainer(
            for: BrowserTrack.self, CollectionPreferences.self, Playlist.self, PlaylistEntry.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let playlist = Playlist(name: playlistName)
        container.mainContext.insert(playlist)
        for title in songTitles {
            let track = BrowserTrack(title: title, artist: "UI Test Artist", bpm: 140, duration: 200)
            container.mainContext.insert(track)
            playlist.append(track)
        }
        return container
        #else
        return nil
        #endif
    }
}
