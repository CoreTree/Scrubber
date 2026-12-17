////
// Created for Scrubber on 12/17/26
//
// The full export, on a generated WAV file, plus the exporter's naming and source-file helpers.

import Foundation
import Testing
@testable import Scrubber

@Suite("Rekordbox exporter")
struct RekordboxExporterTests {
    /// A click track in a temporary folder, with a bookmark to it.
    struct Source {
        let folder: URL
        let audio: URL
        let track: ExportTrack

        init(fileName: String = "Test Artist - A Rather Long Track Title (Extended Club Mix).wav",
             artist: String = "Test Artist", album: String = "Test Album.", key: String = "7A", bpm: Double = 0) throws {
            folder = try TestSupport.temporaryFolder()
            audio = folder.appending(path: fileName)
            try TestSupport.writeClickTrack(to: audio)
            track = ExportTrack(id: UUID(), title: "A Rather Long Track Title", artist: artist, album: album,
                                genre: "Techno", bpm: bpm, duration: 12, key: key, sourceBookmark: try audio.bookmarkData())
        }
    }

    @Test func exportsEverything() async throws {
        let source = try Source()
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(source.folder); TestSupport.remove(root) }
        let unlinked = ExportTrack(id: UUID(), title: "Old", artist: "Someone", album: "", genre: "",
                                   bpm: 128, duration: 100, key: "", sourceBookmark: nil)

        let result = try await RekordboxExporter.export(
            playlists: [ExportPlaylist(name: "Warm Up", trackIDs: [source.track.id, unlinked.id, source.track.id]),
                        ExportPlaylist(name: "Empty", trackIDs: [])],
            tracks: [source.track, unlinked], to: root) { _ in }

        #expect(result.exportedTracks == 1)
        #expect(result.playlists == 2)
        #expect(result.skipped.count == 1)
        #expect(result.skipped.first?.contains("Someone – Old") == true)

        // The song is copied byte for byte, into Contents/{artist}/{album}/{name ≤ 48 characters}.
        let fileName = "Test Artist - A Rather Long Track Title (Ext.wav"
        #expect(fileName.count == 48)
        let copied = root.appending(path: "Contents/Test Artist/Test Album_/\(fileName)")
        #expect(try Data(contentsOf: copied) == Data(contentsOf: source.audio))

        for path in ["PIONEER/rekordbox/export.pdb", "PIONEER/rekordbox/exportExt.pdb",
                     "PIONEER/rekordbox/exportLibrary.db", "PIONEER/rekordbox/exportSyncCore.db",
                     "PIONEER/rekordbox/RBFLTR.DAT", "PIONEER/DEVSETTING.DAT", "PIONEER/DJMMYSETTING.DAT",
                     "PIONEER/MYSETTING.DAT", "PIONEER/MYSETTING2.DAT", "PIONEER/djprofile.nxs",
                     "PIONEER/USBANLZ/P001/00000001/ANLZ0000.DAT", "PIONEER/USBANLZ/P001/00000001/ANLZ0000.EXT",
                     "PIONEER/USBANLZ/P001/00000001/ANLZ0000.2EX"] {
            #expect(FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false)), "\(path)")
        }
        // gcred.dat comes from a git-ignored file, so a fresh checkout may not have it.
        let gcred = root.appending(path: "PIONEER/extracted/gcred.dat")
        #expect(FileManager.default.fileExists(atPath: gcred.path(percentEncoded: false))
                || result.warnings.contains { $0.contains("gcred.dat") })

        // Both OneLibrary databases decrypt and describe the export.
        let key = try OneLibraryWriter.databaseKey()
        for name in ["exportLibrary.db", "exportSyncCore.db"] {
            let encrypted = try Data(contentsOf: root.appending(path: "PIONEER/rekordbox/\(name)"))
            let db = try TestSupport.decryptSQLCipher(encrypted, passphrase: key)
            let content = try TestSupport.query(db, "SELECT title, path, fileName, fileType, bitDepth, samplingRate, length FROM content")
            #expect(content == [["A Rather Long Track Title", "/Contents/Test Artist/Test Album_/\(fileName)",
                                 fileName, "11", "16", "44100", "12"]], "\(name)")
            #expect(try TestSupport.query(db, "SELECT name FROM key") == [["Dm"]], "\(name)")
            // The skipped song is left out; the repeated one stays repeated.
            #expect(try TestSupport.query(db, "SELECT content_id FROM playlist_content WHERE playlist_id = 1 ORDER BY sequenceNo")
                    == [["1"], ["1"]], "\(name)")
            #expect(try TestSupport.query(db, "SELECT name FROM playlist ORDER BY playlist_id") == [["Warm Up"], ["Empty"]])
        }

        // The analysis file points back at the copied song.
        let dat = try Data(contentsOf: root.appending(path: "PIONEER/USBANLZ/P001/00000001/ANLZ0000.DAT"))
        #expect(dat.starts(with: Data("PMAI".utf8)))
        let pathUTF16 = Data(("/Contents/Test Artist/Test Album_/" + fileName).utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
        #expect(dat.range(of: pathUTF16) != nil)
    }

    @Test func detectsBPMWhenTrackHasNone() async throws {
        let source = try Source(key: "", bpm: 0)
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(source.folder); TestSupport.remove(root) }
        _ = try await RekordboxExporter.export(playlists: [ExportPlaylist(name: "P", trackIDs: [source.track.id])],
                                               tracks: [source.track], to: root) { _ in }
        let encrypted = try Data(contentsOf: root.appending(path: "PIONEER/rekordbox/exportLibrary.db"))
        let db = try TestSupport.decryptSQLCipher(encrypted, passphrase: OneLibraryWriter.databaseKey())
        // The click track is at 120 BPM.
        #expect(try TestSupport.query(db, "SELECT bpmx100 FROM content") == [["12000"]])
    }

    /// A typed name is used (trimmed); a blank one falls back to the folder's name, since a
    /// temporary folder isn't the top of a drive.
    @Test(arguments: [("  Lynx USB  ", "Lynx USB"), ("", nil), ("   ", nil)])
    func deviceName(typed: String, expected: String?) async throws {
        let source = try Source()
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(source.folder); TestSupport.remove(root) }
        _ = try await RekordboxExporter.export(playlists: [ExportPlaylist(name: "P", trackIDs: [source.track.id])],
                                               tracks: [source.track], to: root, deviceName: typed) { _ in }
        let expectedName = expected ?? root.lastPathComponent
        let encrypted = try Data(contentsOf: root.appending(path: "PIONEER/rekordbox/exportLibrary.db"))
        let db = try TestSupport.decryptSQLCipher(encrypted, passphrase: OneLibraryWriter.databaseKey())
        #expect(try TestSupport.query(db, "SELECT deviceName FROM property") == [[expectedName]])
        // export.pdb stores it as a DeviceSQL string: ASCII names are a length byte then the text.
        let pdb = try Data(contentsOf: root.appending(path: "PIONEER/rekordbox/export.pdb"))
        #expect(pdb.range(of: Data(expectedName.utf8)) != nil)
    }

    @Test func suggestedDeviceNameForAFolderIsItsName() throws {
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(root) }
        #expect(RekordboxExporter.suggestedDeviceName(for: root) == root.lastPathComponent)
    }

    @Test func suggestedDeviceNameForADriveIsItsLabel() throws {
        let volume = URL(filePath: "/", directoryHint: .isDirectory)
        let label = try #require(try volume.resourceValues(forKeys: [.volumeNameKey]).volumeName)
        #expect(RekordboxExporter.suggestedDeviceName(for: volume) == label)
    }

    @Test func failsWhenNothingCanBeExported() async throws {
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(root) }
        let track = ExportTrack(id: UUID(), title: "T", artist: "", album: "", genre: "", bpm: 0, duration: 0,
                                key: "", sourceBookmark: nil)
        await #expect(throws: RekordboxExporterError.self) {
            try await RekordboxExporter.export(playlists: [ExportPlaylist(name: "P", trackIDs: [track.id])],
                                               tracks: [track], to: root) { _ in }
        }
    }

    @Test func reportsProgressUpToDone() async throws {
        let source = try Source()
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(source.folder); TestSupport.remove(root) }
        let updates = await ProgressLog()
        _ = try await RekordboxExporter.export(playlists: [ExportPlaylist(name: "P", trackIDs: [source.track.id])],
                                               tracks: [source.track], to: root) { updates.values.append($0.fraction) }
        let fractions = await updates.values
        #expect(fractions.first == 0)
        #expect(fractions.last == 1)
        #expect(fractions == fractions.sorted())
    }

    @MainActor final class ProgressLog { var values: [Double] = [] }

    // MARK: - Source files

    @Test func sourceStatus() throws {
        #expect(SourceFileStatus.check(nil) == .notLinked)
        let source = try Source()
        defer { TestSupport.remove(source.folder) }
        #expect(SourceFileStatus.check(source.track.sourceBookmark) == .available)
        try FileManager.default.removeItem(at: source.audio)
        #expect(SourceFileStatus.check(source.track.sourceBookmark) == .missing)
    }

    // MARK: - Names

    @Test(arguments: [
        ("A.F.B.1.", "A.F.B.1_"),
        ("AC/DC: Live?", "AC_DC_ Live_"),
        ("  Spaced  ", "Spaced"),
        ("Tab\there", "Tab_here"),
        ("", "Fallback"),
        ("   ", "Fallback"),
        ("坂本龍一", "坂本龍一"),
    ])
    func sanitizedNames(input: String, expected: String) {
        #expect(RekordboxExporter.sanitized(input, fallback: "Fallback") == expected)
    }

    @Test func fileNamesAreShortenedAndUnique() {
        var used = Set<String>()
        let long = URL(filePath: "/x/" + String(repeating: "a", count: 80) + ".flac")
        let first = RekordboxExporter.uniqueFileName(for: long, in: "A/B", usedPaths: &used)
        let second = RekordboxExporter.uniqueFileName(for: long, in: "A/B", usedPaths: &used)
        let otherFolder = RekordboxExporter.uniqueFileName(for: long, in: "A/C", usedPaths: &used)
        #expect(first.count == 48 && first.hasSuffix(".flac"))
        #expect(second.count == 48 && second.hasSuffix(" (2).flac"))
        #expect(otherFolder == first)

        // FAT is case-insensitive.
        let lower = RekordboxExporter.uniqueFileName(for: URL(filePath: "/x/song.mp3"), in: "A/B", usedPaths: &used)
        let upper = RekordboxExporter.uniqueFileName(for: URL(filePath: "/y/SONG.mp3"), in: "A/B", usedPaths: &used)
        #expect(lower == "song.mp3" && upper == "SONG (2).mp3")
    }

    @Test(arguments: [("7A", "Dm"), ("8B", "C"), ("2A", "Ebm"), ("2B", "F#"), ("4A", "Fm"), ("12B", "E")])
    func rekordboxKeyNames(camelot: String, name: String) throws {
        #expect(try #require(MusicalKey(camelot: camelot)).rekordboxName == name)
    }

    @Test func waveformIsNormalised() throws {
        let slices = (0..<200).map { i in
            SpectrumSlice(id: i, startTime: Double(i) / 150, endTime: Double(i + 1) / 150, frequency: i < 100 ? 0 : 100,
                          level: i < 100 ? 0 : Float(i), low: Float(i) * 2, mid: 0, high: 1)
        }
        let wf = try #require(RekordboxExporter.waveform(from: SpectrumAnalysis(duration: 200.0 / 150, slices: slices)))
        #expect(wf.peak.count == 200 && wf.rate == 150)
        #expect(wf.peak.allSatisfy { (0...1).contains($0) })
        #expect(wf.peak[0] == 0 && wf.peak[199] == 1)
        #expect(wf.mid.allSatisfy { $0 == 0 })
        #expect(wf.high.allSatisfy { $0 == 1 })
        #expect(RekordboxExporter.waveform(from: SpectrumAnalysis(duration: 0, slices: [])) == nil)
    }
}
