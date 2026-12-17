////
// Created for Scrubber on 12/17/26
//
// The rekordbox file writers. Golden hashes are of the files Export_py wrote for the same input,
// so these tests pin the Swift port to the Python reference byte for byte.

import Foundation
import Testing
@testable import Scrubber

@Suite("PDB writer")
struct PDBWriterTests {
    @Test func exportPDBMatchesPythonReference() throws {
        let data = try PDBWriter.exportPDB(TestSupport.fixtureLibrary())
        #expect(data.count == 241_664)
        #expect(data.count % 4096 == 0)
        #expect(TestSupport.sha256(data) == "cb4270bc5066cf8abd2e5d790dfff9bbc525b51d964bce652f6be3e39bfece41")
    }

    @Test func exportExtPDBMatchesPythonReference() throws {
        let data = try PDBWriter.exportExtPDB(TestSupport.fixtureLibrary())
        #expect(data.count == 90_112)
        #expect(TestSupport.sha256(data) == "baf4a1d083c760fb977d0e4928d1096a8096fb7a6d798ec93d3d41a4bde9c0d8")
    }

    @Test func outputIsDeterministic() throws {
        let library = TestSupport.fixtureLibrary()
        #expect(try PDBWriter.exportPDB(library) == PDBWriter.exportPDB(library))
    }

    @Test func emptyLibraryStillWrites() throws {
        var library = RekordboxLibrary.new()
        library.properties.createdDate = "2026-01-01"
        let data = try PDBWriter.exportPDB(library)
        #expect(data.count > 0 && data.count % 4096 == 0)
    }
}

@Suite("ANLZ writer")
struct AnlzWriterTests {
    @Test func analysisMatchesPythonReference() {
        let files = AnlzWriter.newAnalysis(trackPath: "/Contents/Björk/Album 1/Track 1.wav", bpm: 123.45,
                                          duration: 20.3, firstBeatMs: 37, waveform: TestSupport.fixtureWaveform())
        #expect(files.keys.sorted() == ["2EX", "DAT", "EXT"])
        #expect(files["DAT"].map(TestSupport.sha256) == "5b9b310b4d666ac9ab78655b0a0c8503e3c91668502249e3c677b9c5ac78d5cf")
        #expect(files["EXT"].map(TestSupport.sha256) == "054132390c633d2d6505af369d115979e793b02ed6c4a7566b35be03e3692000")
        #expect(files["2EX"].map(TestSupport.sha256) == "55e06d538037e209fef03146da5ee5745b1ff2b56779f47ab1f166fc20f58e39")
    }

    @Test func flatWaveformMatchesPythonReference() {
        let files = AnlzWriter.newAnalysis(trackPath: "/Contents/x.mp3", bpm: 128, duration: 61.7)
        #expect(files["DAT"].map(TestSupport.sha256) == "fda59e7840fab2d5c517253c8ae90017a9075e30ea68fc9fca7267d474da8adf")
        #expect(files["EXT"].map(TestSupport.sha256) == "985e3f0be4ea96adb3a5257b21c39e87a4e7c63834c33f7fc6e615fc8408400d")
        #expect(files["2EX"].map(TestSupport.sha256) == "e3bbac0ce99fa5587bee59914824587c322cd71df8e011ba50d10134bf41f224")
    }

    @Test func filesStartWithHeaderAndLength() throws {
        for (_, data) in AnlzWriter.newAnalysis(trackPath: "/Contents/a.wav", bpm: 120, duration: 5) {
            let bytes = [UInt8](data)
            #expect(Array(bytes[0..<4]) == Array("PMAI".utf8))
            let length = bytes[8..<12].reduce(0) { $0 << 8 | Int($1) }
            #expect(length == bytes.count)
        }
    }

    @Test func zeroBPMGivesEmptyBeatGrid() throws {
        let dat = try #require(AnlzWriter.newAnalysis(trackPath: "/a.wav", bpm: 0, duration: 10)["DAT"])
        let bytes = [UInt8](dat)
        let pqtz = try #require(bytes.indices.dropLast(4).first { Array(bytes[$0..<($0 + 4)]) == Array("PQTZ".utf8) })
        // Beat count is the last u32 of PQTZ's 24-byte header.
        let count = bytes[(pqtz + 20)..<(pqtz + 24)].reduce(0) { $0 << 8 | Int($1) }
        #expect(count == 0)
    }

    @Test func constantBeatGrid() {
        let beats = AnlzWriter.constantBeatGrid(bpm: 120, durationMs: 2000, firstBeatMs: 100)
        #expect(beats.map(\.timeMs) == [100, 600, 1100, 1600])
        #expect(beats.map(\.beat) == [1, 2, 3, 4])
        #expect(beats.allSatisfy { $0.tempo == 12_000 })
    }

    @Test(arguments: [(0.5, 0), (1.5, 2), (2.5, 2), (-0.5, 0), (3.49, 3)])
    func roundsHalfToEvenLikePython(value: Double, expected: Int) {
        #expect(AnlzWriter.roundHalfEven(value) == expected)
    }

    @Test func resampleMaxPools() {
        let wf = AnlzWaveform(peak: [0.1, 0.9, 0.2, 0.3], low: [0, 0, 0, 1], mid: [1, 0, 0, 0], high: [0, 0, 0, 0])
        let half = wf.resampled(to: 2)
        #expect(half.peak == [0.9, 0.3])
        #expect(half.low == [0, 1])
        #expect(half.mid == [1, 0])
        #expect(wf.resampled(to: 8).peak.count == 8)
    }

    @Test func packingClampsToBitWidths() {
        #expect(AnlzWriter.packBlue(height: 40, whiteness: 9) == 0xFF)
        #expect(AnlzWriter.packBlue(height: 3, whiteness: 1) == 0x23)
        #expect(AnlzWriter.packColor5(low: 7, mid: 0, high: 0, height: 31) == 0xE07C)
    }
}

@Suite("Settings files")
struct SettingsFileTests {
    /// The files from a real rekordbox export.
    static let reference: [String: String] = [
        "DEVSETTING.DAT": "6000000050494f4e45455220444a0000000000000000000000000000000000000000000072656b6f7264626f780000000000000000000000000000000000000000000000372e322e31390000000000000000000000000000000000000000000000000000200000007856341201000000010101010101010101000000000000000000000000000000e1980000",
        "DJMMYSETTING.DAT": "6000000050696f6e656572444a000000000000000000000000000000000000000000000072656b6f7264626f780000000000000000000000000000000000000000000000312e3030300000000000000000000000000000000000000000000000000000003400000078563412010000002000000081828080818180818080858280808284818100000000000000000000000000000000000000000000b0070000",
        "MYSETTING.DAT": "6000000050494f4e4545520000000000000000000000000000000000000000000000000072656b6f7264626f780000000000000000000000000000000000000000000000302e3030310000000000000000000000000000000000000000000000000000002800000078563412020000008183818881018281810101018280808180818000008100008181818081800000487a0000",
        "MYSETTING2.DAT": "6000000050494f4e4545520000000000000000000000000000000000000000000000000072656b6f7264626f780000000000000000000000000000000000000000000000302e30303100000000000000000000000000000000000000000000000000000028000000818083838180800000008081850000000000000000000000000000000000000000000000000000007a9c0000",
    ]

    static let rbfltr = "464d414900000074000000e80000000050494f4e45455220444a2020202020202020202020202020202020202020202043444a2d33303030202020202020202020202020202020202020202020202020332e3232202020202020202020202020202020202020202020202020202020200000000446434e44000000140000001c000000060006000200002fbc000035d446434e4400000014000000240000000c00110004000000100000000f0000000e0000001246434e44000000140000001c0000000700000002000000030000000046434e4400000014000000180000000f0011000100000000"

    @Test func settingsFilesMatchRealExport() {
        for file in PioneerSettingsWriter.defaults {
            #expect(file.data() == TestSupport.bytes(hex: Self.reference[file.fileName] ?? ""), "\(file.fileName)")
        }
    }

    @Test func checksumFollowsEdits() {
        var file = PioneerSettingsWriter.playerSettings
        file.payload[9] ^= 0x01
        let bytes = [UInt8](file.data())
        let crc = UInt16(bytes[bytes.count - 4]) | UInt16(bytes[bytes.count - 3]) << 8
        #expect(crc == CRC16XModem.checksum(file.payload[...]))
        #expect(file.data() != TestSupport.bytes(hex: Self.reference["MYSETTING.DAT"] ?? ""))
    }

    @Test func crc16XModemKnownValue() {
        #expect(CRC16XModem.checksum(Array("123456789".utf8)[...]) == 0x31C3)
    }

    @Test func djProfileMatchesRealExport() {
        // The real file: ids and timestamp, 16 zero bytes, a second id, then the NUL-padded name.
        var expected = TestSupport.bytes(hex: "006b12670000019fdd7df6c1" + String(repeating: "00", count: 16) + "44906360")
        expected += Data("Austin Bennett".utf8)
        expected += Data(count: 160 - expected.count)
        #expect(DJProfile().data() == expected)
    }

    @Test func djProfileNameIsTruncatedOnCharacterBoundary() {
        var profile = DJProfile()
        profile.name = String(repeating: "é", count: 100)   // 200 UTF-8 bytes
        let data = profile.data()
        #expect(data.count == 160)
        let name = data[32...].prefix { $0 != 0 }
        #expect(name.count == 126)                          // 63 whole "é"s, then NULs
        #expect(String(data: Data(name), encoding: .utf8) != nil)
    }

    @Test func playerFilterMatchesRealExport() {
        #expect(PlayerFilter().data() == TestSupport.bytes(hex: Self.rbfltr))
    }

    @Test func gcredFormat() {
        #expect(GCredFile(token: "abc").data() == Data("abc\r\n".utf8))
    }

    @Test func writersCreateFilesUnderPioneer() throws {
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(root) }
        try PioneerSettingsWriter.write(toExportRoot: root)
        try DJProfile().write(toExportRoot: root)
        try PlayerFilter().write(toExportRoot: root)
        try GCredFile(token: "abc").write(toExportRoot: root)
        for path in ["PIONEER/DEVSETTING.DAT", "PIONEER/DJMMYSETTING.DAT", "PIONEER/MYSETTING.DAT",
                     "PIONEER/MYSETTING2.DAT", "PIONEER/djprofile.nxs", "PIONEER/rekordbox/RBFLTR.DAT",
                     "PIONEER/extracted/gcred.dat"] {
            #expect(FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false)), "\(path)")
        }
    }
}

@Suite("Rekordbox library")
struct RekordboxLibraryTests {
    @Test func crc32KnownValue() {
        #expect(CRC32.checksum(Array("123456789".utf8)) == 0xCBF4_3926)
    }

    @Test func analyzePath() {
        #expect(RekordboxLibrary.autoAnalyzePath(trackId: 1) == "/PIONEER/USBANLZ/P001/00000001/ANLZ0000.DAT")
        #expect(RekordboxLibrary.autoAnalyzePath(trackId: 0x1ABC) == "/PIONEER/USBANLZ/PABC/00001ABC/ANLZ0000.DAT")
    }

    @Test func finalizeFillsDefaultsAndSorts() throws {
        var library = RekordboxLibrary.new()
        var b = RekordboxTrack(id: 2); b.filePath = "/Contents/A/b.wav"
        library.tracks = [b, RekordboxTrack(id: 1)]
        try library.finalize(today: Date(timeIntervalSince1970: 0))
        #expect(library.tracks.map(\.id) == [1, 2])
        #expect(library.tracks[1].filename == "b.wav")
        #expect(!library.properties.createdDate.isEmpty)
        #expect(library.tracks.allSatisfy { $0.dateAdded == library.properties.createdDate })
        #expect(library.properties.myTagMasterId & 0x8000_0000 != 0)
    }

    /// Libraries `finalize()` must refuse.
    static let invalidLibraries: [(String, RekordboxLibrary)] = {
        func library(_ tracks: [RekordboxTrack], playlists: [RekordboxPlaylist] = []) -> RekordboxLibrary {
            var library = RekordboxLibrary.new()
            library.tracks = tracks
            library.playlists = playlists
            return library
        }
        var badColor = RekordboxTrack(id: 1); badColor.color = "Magenta"
        var badRating = RekordboxTrack(id: 1); badRating.rating = 6
        var badTag = RekordboxTrack(id: 1); badTag.tags = ["NoSlash"]
        return [
            ("duplicate id", library([RekordboxTrack(id: 1), RekordboxTrack(id: 1)])),
            ("zero id", library([RekordboxTrack(id: 0)])),
            ("unknown colour", library([badColor])),
            ("rating over 5", library([badRating])),
            ("tag without category", library([badTag])),
            ("playlist with unknown track",
             library([RekordboxTrack(id: 1)], playlists: [RekordboxPlaylist(id: 1, name: "P", trackIds: [99])])),
            ("playlist with unknown parent",
             library([], playlists: [RekordboxPlaylist(id: 1, name: "P", parentId: 7)])),
        ]
    }()

    @Test(arguments: invalidLibraries)
    func finalizeRejectsBadInput(reason: String, library: RekordboxLibrary) {
        #expect(throws: RekordboxLibraryError.self, "\(reason)") {
            var copy = library
            try copy.finalize()
        }
    }

    @Test func resolveNumbersByFirstAppearance() throws {
        var library = RekordboxLibrary.new()
        var a = RekordboxTrack(id: 1); a.artist = "Zed"; a.remixer = "Amy"; a.album = "X"; a.key = "Dm"
        var b = RekordboxTrack(id: 2); b.artist = "Amy"; b.albumArtist = "Bob"; b.album = "X"; b.key = "Dm"
        library.tracks = [b, a]
        try library.finalize()
        let resolved = library.resolve()
        #expect(resolved.artists == ["Zed": 1, "Amy": 2, "Bob": 3])
        // Same album name with a different album artist is a different album.
        #expect(resolved.albums.count == 2)
        #expect(resolved.keys == ["Dm": 1])
        #expect(resolved.colors["Pink"] == 1 && resolved.colors["Purple"] == 8)
    }

    @Test func tagsGetStableIds() throws {
        var library = RekordboxLibrary.new()
        var track = RekordboxTrack(id: 1); track.tags = ["Mood/Dark", "Mood/Dark"]
        library.tracks = [track]
        try library.finalize()
        #expect(library.tracks[0].tags == ["Mood/Dark"])
        let id = try #require(library.resolve().tagIds["Mood/Dark"])
        #expect(id == Int(CRC32.checksum(Array("Mood/Dark".utf8)) | 0x1000_0000))
    }

    @Test(arguments: [("mp3", RekordboxFileType.mp3), ("WAV", .wav), ("aif", .aiff), ("m4a", .m4a), ("flac", .flac)])
    func fileTypes(ext: String, type: RekordboxFileType) {
        #expect(RekordboxFileType(fileExtension: ext) == type)
    }

    @Test func unsupportedFileType() {
        #expect(RekordboxFileType(fileExtension: "ogg") == nil)
    }
}
