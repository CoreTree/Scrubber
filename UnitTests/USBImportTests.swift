////
// Created for Scrubber on 12/17/26
//
// Reading a rekordbox USB's exportLibrary.db and cloning it into the collection. The drives
// are made by our own exporter, which is checked against real rekordbox output elsewhere.

import Foundation
import SwiftData
import Testing
@testable import Scrubber

@Suite("OneLibrary reader")
struct OneLibraryReaderTests {
    @Test func readsBackWhatTheWriterWrote() throws {
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(root) }
        let url = root.appending(path: OneLibraryReader.relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture = TestSupport.fixtureLibrary()
        try OneLibraryWriter.write(fixture, to: url)

        let library = try OneLibraryReader.read(driveAt: root)
        #expect(library.deviceName == "TESTUSB")
        #expect(library.tracks.count == 40)
        #expect(Set(library.tracks.map(\.title)) == Set(fixture.tracks.map(\.title)))
        let unicode = try #require(library.tracks.first { $0.title == "Ünïcödé Tïtle 7" })
        let original = try #require(fixture.tracks.first { $0.title == "Ünïcödé Tïtle 7" })
        #expect(unicode.artist == original.artist)
        #expect(unicode.album == original.album)
        #expect(unicode.genre == original.genre)
        #expect(unicode.key == original.key)
        #expect(unicode.path == original.filePath)
        #expect(abs(unicode.bpm - original.bpm) < 0.01)
        #expect(unicode.duration == Double(original.duration))

        // The folder is left out; its playlist comes first because the folder is first.
        #expect(library.playlists.map(\.name) == ["Warm Up", "Peak"])
        let warmUp = library.playlists[0]
        let titles = warmUp.trackIDs.compactMap { id in library.tracks.first { $0.id == id }?.title }
        #expect(titles == ["Track Number 1", "Track Number 2", "Track Number 3", "Track Number 1"])
        #expect(library.playlists[1].trackIDs.count == 40)
    }

    @Test func missingLibraryIsReported() throws {
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(root) }
        #expect(throws: OneLibraryReaderError.self) { try OneLibraryReader.read(driveAt: root) }
    }

    @Test func wrongKeyIsReported() throws {
        let plain = try OneLibraryWriter.plaintextDatabase(TestSupport.fixtureLibrary())
        let encrypted = try OneLibraryWriter.encrypt(plain, passphrase: "right")
        #expect(throws: OneLibraryReaderError.self) {
            try OneLibraryReader.decrypt(encrypted, passphrase: "wrong")
        }
    }

    @Test func decryptUndoesEncrypt() throws {
        let plain = try OneLibraryWriter.plaintextDatabase(TestSupport.fixtureLibrary())
        let encrypted = try OneLibraryWriter.encrypt(plain, passphrase: "pass")
        var decrypted = try OneLibraryReader.decrypt(encrypted, passphrase: "pass")
        // Only the journal-mode bytes differ: the copy is switched out of WAL mode.
        #expect(decrypted[18] == 1 && decrypted[19] == 1)
        decrypted[18] = plain[18]
        decrypted[19] = plain[19]
        #expect(decrypted == plain)
    }

    /// A WAL that doesn't belong (wrong page size, garbage) is ignored rather than fatal.
    @Test func unusableWALIsIgnored() throws {
        let plain = try OneLibraryWriter.plaintextDatabase(TestSupport.fixtureLibrary())
        let encrypted = try OneLibraryWriter.encrypt(plain, passphrase: "pass")
        let withJunk = try OneLibraryReader.decrypt(encrypted, wal: Data(repeating: 7, count: 10_000), passphrase: "pass")
        #expect(try OneLibraryReader.read(plaintext: withJunk).tracks.count == 40)
    }

    @Test(arguments: [
        ("Dm", 2, true), ("F#", 6, false), ("Ebm", 3, true), ("Abm", 8, true), ("Bbm", 10, true),
        ("B", 11, false), ("C♯ minor", 1, true), ("a min", 9, true), ("8B", 0, false), ("7A", 2, true),
    ])
    func parsesKeyNames(name: String, tonic: Int, isMinor: Bool) {
        #expect(MusicalKey(rekordboxName: name) == MusicalKey(tonic: tonic, isMinor: isMinor))
    }

    @Test(arguments: ["", "H", "Dx", "13A", "Cmajor7"])
    func rejectsOtherKeyNames(name: String) {
        #expect(MusicalKey(rekordboxName: name) == nil)
    }

    @Test func keyNamesRoundTrip() {
        for tonic in 0..<12 {
            for isMinor in [false, true] {
                let key = MusicalKey(tonic: tonic, isMinor: isMinor)
                #expect(MusicalKey(rekordboxName: key.rekordboxName) == key)
            }
        }
    }

    @Test(arguments: [
        ("/Contents/A/B/x.wav", "Contents/A/B/x.wav"), ("Contents/x.wav", "Contents/x.wav"),
        ("/Contents/./x.wav", "Contents/x.wav"),
    ])
    func safePaths(path: String, expected: String) {
        #expect(USBImporter.safeRelativePath(path) == expected)
    }

    @Test(arguments: ["", "/", "/Contents/../../etc/passwd", "../x.wav"])
    func unsafePaths(path: String) {
        #expect(USBImporter.safeRelativePath(path) == nil)
    }
}

@MainActor
@Suite("USB import")
struct USBImporterTests {
    /// A drive exported by `RekordboxExporter` with one click track in "Warm Up" (twice) and
    /// "Peak", plus an in-memory collection and a folder to import into.
    @MainActor final class Fixture {
        let drive: URL
        let storage: URL
        let sourceFolder: URL
        let container: ModelContainer
        var context: ModelContext { container.mainContext }

        init() async throws {
            drive = try TestSupport.temporaryFolder()
            storage = try TestSupport.temporaryFolder()
            sourceFolder = try TestSupport.temporaryFolder()
            container = try ModelContainer(
                for: BrowserTrack.self, CollectionPreferences.self, Playlist.self, PlaylistEntry.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let audio = sourceFolder.appending(path: "Click.wav")
            try TestSupport.writeClickTrack(to: audio)
            let track = ExportTrack(id: UUID(), title: "Click", artist: "Tester", album: "Tests", genre: "Techno",
                                    bpm: 120, duration: 12, key: "7A", sourceBookmark: try audio.bookmarkData())
            _ = try await RekordboxExporter.export(
                playlists: [ExportPlaylist(name: "Warm Up", trackIDs: [track.id, track.id]),
                            ExportPlaylist(name: "Peak", trackIDs: [track.id])],
                tracks: [track], to: drive, deviceName: "TEST USB") { _ in }
        }

        func library() throws -> USBLibrary { try OneLibraryReader.read(driveAt: drive) }

        func runImport(playlists names: Set<String>? = nil, includeAll: Bool = true) async throws -> USBImportResult {
            let library = try library()
            let ids = Set(library.playlists.filter { names?.contains($0.name) ?? true }.map(\.id))
            return try await USBImporter.importLibrary(library, playlistIDs: ids, includeAllTracks: includeAll,
                                                       from: drive, into: context, storage: storage) { _ in }
        }

        func tracks() throws -> [BrowserTrack] { try context.fetch(FetchDescriptor<BrowserTrack>()) }
        func playlists() throws -> [Playlist] {
            try context.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.createdAt)]))
        }

        deinit {
            TestSupport.remove(drive)
            TestSupport.remove(storage)
            TestSupport.remove(sourceFolder)
        }
    }

    @Test func clonesSongsAndPlaylists() async throws {
        let fixture = try await Fixture()
        let library = try fixture.library()
        #expect(library.deviceName == "TEST USB")

        let result = try await fixture.runImport()
        #expect(result.addedTracks == 1)
        #expect(result.createdPlaylists == 2)
        #expect(result.skipped.isEmpty)

        let track = try #require(try fixture.tracks().first)
        #expect(track.title == "Click" && track.artist == "Tester" && track.album == "Tests" && track.genre == "Techno")
        #expect(track.key == "7A")
        #expect(abs(track.bpm - 120) < 0.01)
        #expect(SourceFileStatus.check(track.sourceBookmark) == .available)

        // The copy lives under storage, at the drive's path, byte for byte.
        let usbPath = try #require(library.tracks.first?.path)
        let copy = fixture.storage.appending(path: String(usbPath.dropFirst()))
        #expect(try Data(contentsOf: copy) == Data(contentsOf: fixture.drive.appending(path: String(usbPath.dropFirst()))))

        let playlists = try fixture.playlists()
        #expect(Set(playlists.map(\.name)) == ["Warm Up", "Peak"])
        let warmUp = try #require(playlists.first { $0.name == "Warm Up" })
        // The repeat survives, so duplicates are allowed on that playlist.
        #expect(warmUp.allowsDuplicates)
        #expect(warmUp.orderedEntries.compactMap(\.track?.title) == ["Click", "Click"])
    }

    @Test func importingAgainChangesNothing() async throws {
        let fixture = try await Fixture()
        _ = try await fixture.runImport()
        let again = try await fixture.runImport()
        #expect(again.addedTracks == 0)
        #expect(again.existingTracks == 1)
        #expect(again.createdPlaylists == 0 && again.updatedPlaylists == 0)
        #expect(try fixture.tracks().count == 1)
        #expect(try fixture.playlists().count == 2)
    }

    @Test func linksSongsThatHadNoFile() async throws {
        let fixture = try await Fixture()
        let unlinked = BrowserTrack(title: "Click", artist: "Tester", bpm: 0, duration: 12)
        fixture.context.insert(unlinked)

        let result = try await fixture.runImport()
        #expect(result.relinkedTracks == 1)
        #expect(result.addedTracks == 0)
        #expect(try fixture.tracks().count == 1)
        #expect(SourceFileStatus.check(unlinked.sourceBookmark) == .available)
    }

    @Test func addsMissingSongsToSameNamedPlaylist() async throws {
        let fixture = try await Fixture()
        let existing = Playlist(name: "Peak")
        fixture.context.insert(existing)

        let result = try await fixture.runImport(playlists: ["Peak"], includeAll: false)
        #expect(result.updatedPlaylists == 1)
        #expect(result.createdPlaylists == 0)
        #expect(existing.orderedEntries.compactMap(\.track?.title) == ["Click"])
        #expect(try fixture.playlists().count == 1)
    }

    @Test func onlyChosenPlaylistsAreImported() async throws {
        let fixture = try await Fixture()
        _ = try await fixture.runImport(playlists: ["Peak"], includeAll: false)
        #expect(try fixture.playlists().map(\.name) == ["Peak"])
    }

    @Test func missingFileIsSkipped() async throws {
        let fixture = try await Fixture()
        let path = try #require(try fixture.library().tracks.first?.path)
        try FileManager.default.removeItem(at: fixture.drive.appending(path: String(path.dropFirst())))

        let result = try await fixture.runImport()
        #expect(result.addedTracks == 0)
        #expect(result.skipped.count == 1)
        #expect(result.skipped.first?.contains("Tester – Click") == true)
        // The playlists still come over, just empty.
        #expect(try fixture.playlists().allSatisfy { $0.entries.isEmpty })
    }
}
