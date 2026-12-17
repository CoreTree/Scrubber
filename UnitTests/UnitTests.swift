////
// Created for Scrubber on 12/15/26
//
// Shared helpers for the unit tests: temporary folders, a fixed rekordbox library, a synthetic
// WAV file, a SQLCipher 4 page decrypter and a tiny SQLite reader.

import AVFoundation
import CommonCrypto
import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import Scrubber

enum TestSupport {
    /// A new, empty folder that's deleted with `remove(_:)`.
    static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "ScrubberTests-\(UUID().uuidString)",
                                                                   directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func bytes(hex: String) -> Data {
        Data(PDBWriter.bytes(hex: hex))
    }

    // MARK: - Fixture library

    /// The library also built with Export_py when the Swift writers were checked against it.
    /// The golden hashes in the tests are of the Python output for exactly this library.
    static func fixtureLibrary() -> RekordboxLibrary {
        var lib = RekordboxLibrary.new()
        lib.properties.createdDate = "2026-12-17"
        lib.properties.deviceName = "TESTUSB"
        let artists = ["Daft Punk", "Björk", "坂本龍一",
                       "A Very Long Artist Name That Goes On And On For Quite A While Indeed More Than 127", ""]
        for i in 1...40 {
            var t = RekordboxTrack(id: i * 3)
            t.title = i % 7 == 0 ? "Ünïcödé Tïtle \(i)" : "Track Number \(i)"
            t.artist = artists[i % artists.count]
            t.albumArtist = i % 3 == 0 ? "Various" : ""
            t.album = i % 4 == 0 ? "" : "Album \(i % 5)"
            t.genre = ["House", "Techno", ""][i % 3]
            t.label = i % 2 == 0 ? "Label \(i % 4)" : ""
            t.key = ["Dm", "Abm", "C", "F#"][i % 4]
            t.color = i % 5 == 0 ? "Red" : ""
            t.bpm = 120 + Double(i) * 0.25
            t.duration = 180 + i
            t.year = 2000 + i
            t.rating = i % 6
            t.comment = i % 2 == 0 ? "Comment \(i)" : ""
            t.filePath = "/Contents/\(t.artist)/\(t.album)/Track \(i).wav"
            t.fileSize = 1_000_000 + i
            t.fileType = [.wav, .mp3, .flac, .aiff, .m4a][i % 5]
            t.bitrate = 1411
            t.bitDepth = 16
            t.analyzePath = RekordboxLibrary.autoAnalyzePath(trackId: t.id)
            if i % 6 == 0 { t.tags = ["Genre/Techno", "Custom/New Tag"] }
            lib.tracks.append(t)
        }
        lib.playlists = [
            RekordboxPlaylist(id: 1, name: "Folder", isFolder: true, sequence: 0),
            RekordboxPlaylist(id: 2, name: "Warm Up", parentId: 1, sequence: 0, trackIds: [3, 6, 9, 3]),
            RekordboxPlaylist(id: 3, name: "Peak", sequence: 1,
                              trackIds: Array(stride(from: 3, through: 120, by: 3)).reversed()),
        ]
        lib.history = [RekordboxHistory(id: 1, name: "HISTORY 001", trackIds: [12, 15])]
        return lib
    }

    /// The waveform used for the golden ANLZ files.
    static func fixtureWaveform() -> AnlzWaveform {
        let n = 3000
        func wave(_ f: Double, _ phase: Double) -> [Double] { (0..<n).map { abs(sin(Double($0) * f + phase)) } }
        return AnlzWaveform(peak: wave(0.013, 0), low: wave(0.021, 1), mid: wave(0.034, 2), high: wave(0.055, 3))
    }

    // MARK: - Audio

    /// Writes a 16-bit stereo WAV: a quiet 440 Hz tone with a short loud click on every beat.
    static func writeClickTrack(to url: URL, seconds: Double = 12, bpm: Double = 120,
                                sampleRate: Double = 44_100) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let beatFrames = Int(sampleRate * 60 / bpm)
        let clickFrames = Int(sampleRate * 0.01)
        for channel in 0..<2 {
            let samples = try #require(buffer.floatChannelData?[channel])
            for i in 0..<Int(frames) {
                let tone = 0.1 * sin(2 * Float.pi * 440 * Float(i) / Float(sampleRate))
                let click: Float = i % beatFrames < clickFrames ? 0.8 * sin(2 * Float.pi * 60 * Float(i) / Float(sampleRate)) : 0
                samples[i] = tone + click
            }
        }
        try file.write(from: buffer)
    }

    // MARK: - SQLCipher 4

    enum DecryptError: Error { case hmacMismatch(page: Int), crypto }

    /// Decrypts a SQLCipher 4 database (default settings) back to a plain SQLite file, checking
    /// every page's HMAC. Independent of `OneLibraryWriter`, apart from the passphrase.
    static func decryptSQLCipher(_ encrypted: Data, passphrase: String) throws -> Data {
        let pageSize = 4096, reserve = 80
        let bytes = [UInt8](encrypted)
        let salt = Array(bytes[0..<16])
        let key = try pbkdf2(Array(passphrase.utf8), salt: salt, rounds: 256_000)
        let hmacKey = try pbkdf2(key, salt: salt.map { $0 ^ 0x3A }, rounds: 2)
        var plain: [UInt8] = []
        for index in 0..<(bytes.count / pageSize) {
            let page = Array(bytes[(index * pageSize)..<((index + 1) * pageSize)])
            let offset = index == 0 ? 16 : 0
            let cipher = Array(page[offset..<(pageSize - reserve)])
            let iv = Array(page[(pageSize - reserve)..<(pageSize - 64)])
            let mac = Array(page[(pageSize - 64)...])
            var expected = [UInt8](repeating: 0, count: 64)
            let pageNumber = UInt32(index + 1)
            let message = cipher + iv + withUnsafeBytes(of: pageNumber.littleEndian, Array.init)
            CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA512), hmacKey, hmacKey.count, message, message.count, &expected)
            guard expected == mac else { throw DecryptError.hmacMismatch(page: index + 1) }
            var out = [UInt8](repeating: 0, count: cipher.count)
            var moved = 0
            let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0), key, key.count,
                                 iv, cipher, cipher.count, &out, out.count, &moved)
            guard status == kCCSuccess else { throw DecryptError.crypto }
            if index == 0 { plain += Array("SQLite format 3\0".utf8) }
            plain += out + [UInt8](repeating: 0, count: reserve)
        }
        return Data(plain)
    }

    private static func pbkdf2(_ password: [UInt8], salt: [UInt8], rounds: UInt32) throws -> [UInt8] {
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBufferPointer { p in
            p.withMemoryRebound(to: CChar.self) {
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), $0.baseAddress, password.count, salt, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), rounds, &derived, derived.count)
            }
        }
        guard status == kCCSuccess else { throw DecryptError.crypto }
        return derived
    }

    // MARK: - SQLite

    /// Runs `sql` against a plain SQLite file and returns every row as text (NULL as "NULL").
    static func query(_ database: Data, _ sql: String) throws -> [[String]] {
        let url = FileManager.default.temporaryDirectory.appending(path: "query-\(UUID().uuidString).db")
        try database.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        // Read-write: the databases are in WAL mode, which SQLite won't open read-only
        // without an existing -shm file.
        guard sqlite3_open_v2(url.path(percentEncoded: false), &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw DecryptError.crypto
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            Issue.record("SQL error: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
            })
        }
        return rows
    }
}
