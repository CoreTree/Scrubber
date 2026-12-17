////
// Created for Scrubber on 12/17/26
//
// SwiftData models: what's saved survives reopening the store, and the playlist and column
// preference rules hold. Most tests use an on-disk store in a temporary folder, closed and
// reopened, so they check real persistence rather than just in-memory objects.

import Foundation
import SwiftData
import Testing
@testable import Scrubber

@MainActor
@Suite("Data classes")
struct DataClassTests {
    static let models: [any PersistentModel.Type] = [
        BrowserTrack.self, CollectionPreferences.self, Playlist.self, PlaylistEntry.self,
        LibraryAlbum.self, LibrarySong.self,
    ]

    /// A store on disk, so it can be closed and reopened.
    @MainActor final class Store {
        let folder: URL
        private(set) var container: ModelContainer
        var context: ModelContext { container.mainContext }

        init() throws {
            folder = try TestSupport.temporaryFolder()
            container = try Self.open(folder)
        }

        /// Saves, then reopens the store from disk.
        func reopen() throws {
            try context.save()
            container = try Self.open(folder)
        }

        private static func open(_ folder: URL) throws -> ModelContainer {
            let configuration = ModelConfiguration(url: folder.appending(path: "Test.store"))
            return try ModelContainer(for: Schema(DataClassTests.models), configurations: configuration)
        }

        deinit { TestSupport.remove(folder) }
    }

    private func makeTrack(_ title: String, in context: ModelContext) -> BrowserTrack {
        let track = BrowserTrack(title: title, artist: "Artist", bpm: 128, duration: 200)
        context.insert(track)
        return track
    }

    private func titles(_ playlist: Playlist) -> [String] {
        playlist.orderedEntries.compactMap { $0.track?.title }
    }

    // MARK: - BrowserTrack

    @Test func trackFieldsSurviveReopening() throws {
        let store = try Store()
        let bookmark = Data([1, 2, 3, 4])
        let track = BrowserTrack(title: "Night Shift", artist: "Example", album: "LP", genre: "Dubstep",
                                 bpm: 140.5, duration: 213.25, key: "4A")
        track.sourceBookmark = bookmark
        store.context.insert(track)
        let id = track.id
        try store.reopen()

        let saved = try #require(try store.context.fetch(FetchDescriptor<BrowserTrack>()).first)
        #expect(saved.id == id)
        #expect(saved.title == "Night Shift" && saved.artist == "Example" && saved.album == "LP")
        #expect(saved.genre == "Dubstep" && saved.key == "4A")
        #expect(saved.bpm == 140.5 && saved.duration == 213.25)
        #expect(saved.sourceBookmark == bookmark)
    }

    @Test func trackDefaults() {
        let track = BrowserTrack(title: "T", artist: "A", bpm: 0, duration: 0)
        #expect(track.album.isEmpty && track.genre.isEmpty && track.key.isEmpty)
        #expect(track.sourceBookmark == nil)
        #expect(track.playlistEntries.isEmpty)
    }

    // MARK: - Playlists

    @Test func playlistOrderSurvivesReopening() throws {
        let store = try Store()
        let playlist = Playlist(name: "Warm Up")
        store.context.insert(playlist)
        for title in ["One", "Two", "Three"] {
            playlist.append(makeTrack(title, in: store.context))
        }
        playlist.move(fromOffsets: [2], toOffset: 0)
        try store.reopen()

        let saved = try #require(try store.context.fetch(FetchDescriptor<Playlist>()).first)
        #expect(saved.name == "Warm Up")
        #expect(titles(saved) == ["Three", "One", "Two"])
        #expect(saved.orderedEntries.map(\.position) == [0, 1, 2])
    }

    @Test func duplicatesFollowTheSetting() throws {
        let store = try Store()
        let playlist = Playlist(name: "P")
        store.context.insert(playlist)
        let track = makeTrack("Song", in: store.context)

        #expect(playlist.append(track))
        #expect(!playlist.canAdd(track))
        #expect(!playlist.append(track))
        #expect(playlist.entries.count == 1)

        playlist.allowsDuplicates = true
        #expect(playlist.append(track))
        #expect(titles(playlist) == ["Song", "Song"])
        #expect(playlist.contains(track))
    }

    @Test func removeKeepsTheTrackAndRenumbers() throws {
        let store = try Store()
        let playlist = Playlist(name: "P")
        store.context.insert(playlist)
        for title in ["A", "B", "C", "D"] {
            playlist.append(makeTrack(title, in: store.context))
        }
        playlist.remove(atOffsets: [1, 2], in: store.context)
        try store.reopen()

        let saved = try #require(try store.context.fetch(FetchDescriptor<Playlist>()).first)
        #expect(titles(saved) == ["A", "D"])
        #expect(saved.orderedEntries.map(\.position) == [0, 1])
        #expect(try store.context.fetchCount(FetchDescriptor<BrowserTrack>()) == 4)
        #expect(try store.context.fetchCount(FetchDescriptor<PlaylistEntry>()) == 2)
    }

    /// `List.onMove` offsets: the destination counts the moved rows too.
    @Test(arguments: [
        ([0], 2, ["B", "A", "C", "D"]),
        ([0], 4, ["B", "C", "D", "A"]),
        ([3], 0, ["D", "A", "B", "C"]),
        ([1, 2], 4, ["A", "D", "B", "C"]),
        ([0, 3], 2, ["B", "A", "D", "C"]),
        ([2], 2, ["A", "B", "C", "D"]),
    ])
    func move(source: [Int], destination: Int, expected: [String]) throws {
        let store = try Store()
        let playlist = Playlist(name: "P")
        store.context.insert(playlist)
        for title in ["A", "B", "C", "D"] {
            playlist.append(makeTrack(title, in: store.context))
        }
        playlist.move(fromOffsets: IndexSet(source), toOffset: destination)
        #expect(titles(playlist) == expected)
    }

    @Test func duplicateCopiesSettingsAndOrder() throws {
        let store = try Store()
        let playlist = Playlist(name: "Peak", allowsDuplicates: true)
        store.context.insert(playlist)
        let a = makeTrack("A", in: store.context)
        playlist.append(a)
        playlist.append(makeTrack("B", in: store.context))
        playlist.append(a)

        let copy = playlist.duplicate(in: store.context)
        #expect(copy.name == "Peak Copy")
        #expect(copy.allowsDuplicates)
        #expect(titles(copy) == ["A", "B", "A"])

        // The copy is independent of the original.
        copy.remove(atOffsets: [0], in: store.context)
        #expect(titles(playlist) == ["A", "B", "A"])
        try store.reopen()
        #expect(try store.context.fetchCount(FetchDescriptor<Playlist>()) == 2)
    }

    @Test func deletingPlaylistKeepsTracks() throws {
        let store = try Store()
        let playlist = Playlist(name: "P")
        store.context.insert(playlist)
        playlist.append(makeTrack("A", in: store.context))
        playlist.append(makeTrack("B", in: store.context))
        try store.context.save()

        store.context.delete(playlist)
        try store.reopen()
        #expect(try store.context.fetchCount(FetchDescriptor<Playlist>()) == 0)
        #expect(try store.context.fetchCount(FetchDescriptor<PlaylistEntry>()) == 0)
        #expect(try store.context.fetchCount(FetchDescriptor<BrowserTrack>()) == 2)
    }

    @Test func deletingTrackRemovesItFromPlaylists() throws {
        let store = try Store()
        let playlist = Playlist(name: "P")
        store.context.insert(playlist)
        let doomed = makeTrack("Doomed", in: store.context)
        playlist.append(makeTrack("Keep", in: store.context))
        playlist.append(doomed)
        try store.context.save()

        store.context.delete(doomed)
        try store.reopen()
        let saved = try #require(try store.context.fetch(FetchDescriptor<Playlist>()).first)
        #expect(titles(saved) == ["Keep"])
        #expect(try store.context.fetchCount(FetchDescriptor<PlaylistEntry>()) == 1)
    }

    // MARK: - Collection preferences

    @Test func columnChoicesSurviveReopening() throws {
        let store = try Store()
        let preferences = CollectionPreferences()
        store.context.insert(preferences)
        #expect(preferences.visibleColumns == TrackColumn.allCases)

        preferences.setVisible(.genre, false)
        preferences.setVisible(.genre, false)   // hiding twice is harmless
        preferences.setVisible(.key, false)
        try store.reopen()

        let saved = try #require(try store.context.fetch(FetchDescriptor<CollectionPreferences>()).first)
        #expect(saved.hiddenColumnNames == ["genre", "key"])
        #expect(!saved.isVisible(.genre))
        #expect(saved.visibleColumns == [.title, .artist, .album, .bpm, .time])

        saved.setVisible(.genre, true)
        #expect(saved.visibleColumns == [.title, .artist, .album, .genre, .bpm, .time])
    }

    @Test func lastColumnCantBeHidden() {
        let preferences = CollectionPreferences()
        for column in TrackColumn.allCases {
            preferences.setVisible(column, false)
        }
        #expect(preferences.visibleColumns == [.key])
    }

    // MARK: - Older models

    @Test func libraryAlbumAndSongSurviveReopening() throws {
        let store = try Store()
        store.context.insert(LibraryAlbum(name: "Album", artist: "Artist", composer: "Composer", bpm: 140,
                                          chord: MusicChords(chord: .D, isMinor: true)))
        store.context.insert(LibrarySong(name: "Song", albumId: "album-1"))
        try store.reopen()

        let album = try #require(try store.context.fetch(FetchDescriptor<LibraryAlbum>()).first)
        #expect(album.name == "Album" && album.artist == "Artist" && album.composer == "Composer" && album.bpm == 140)
        #expect(album.chord.chord == .D && album.chord.isMinor)
        let song = try #require(try store.context.fetch(FetchDescriptor<LibrarySong>()).first)
        #expect(song.name == "Song" && song.albumId == "album-1")
    }
}
