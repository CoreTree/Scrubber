////
// Created for Scrubber on 12/17/26
//
// Reads the tracks and playlists from a rekordbox USB's PIONEER/rekordbox/exportLibrary.db
// (the reader half of Export_py/onelibtool.py, cut down to what the app imports).
//
// The file is SQLCipher 4, so it's decrypted page by page (the reverse of
// `OneLibraryWriter.encrypt`), with any committed pages from exportLibrary.db-wal laid on top,
// then read with the system SQLite.

import Foundation
import SQLite3

nonisolated enum OneLibraryReaderError: LocalizedError {
    case notFound
    case damaged(String)
    case sqlite(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            "This folder doesn't have a rekordbox library (PIONEER/rekordbox/exportLibrary.db). Choose the top of the USB drive. Drives exported by older versions of rekordbox aren't supported yet."
        case .damaged(let detail):
            "The rekordbox library couldn't be read: \(detail)"
        case .sqlite(let message):
            "The rekordbox library couldn't be read: \(message)"
        }
    }
}

/// A track as the USB's library describes it.
nonisolated struct USBTrack: Sendable, Hashable {
    let id: Int
    var title: String
    var artist: String
    var album: String
    var genre: String
    /// rekordbox's key name, e.g. "Dm" or "F#".
    var key: String
    var bpm: Double
    /// Seconds.
    var duration: Double
    /// From the top of the drive, e.g. "/Contents/Artist/Album/Song.mp3".
    var path: String
    var fileSize: Int
}

nonisolated struct USBPlaylist: Sendable, Hashable {
    let id: Int
    var name: String
    var parentID: Int
    var isFolder: Bool
    /// In playlist order; may repeat.
    var trackIDs: [Int]
}

nonisolated struct USBLibrary: Sendable {
    var deviceName: String
    var tracks: [USBTrack]
    /// Playlists only (no folders), in the order rekordbox lists them.
    var playlists: [USBPlaylist]
}

nonisolated enum OneLibraryReader {
    static let relativePath = "PIONEER/rekordbox/exportLibrary.db"

    private static let pageSize = 4096
    private static let saltSize = 16
    private static let reserveSize = 80
    private static let walHeaderSize = 32
    private static let walFrameHeaderSize = 24

    /// Reads the library on the drive (or folder) at `root`.
    static func read(driveAt root: URL, passphrase: String? = nil) throws -> USBLibrary {
        let url = root.appending(path: relativePath)
        guard let encrypted = try? Data(contentsOf: url) else { throw OneLibraryReaderError.notFound }
        let wal = try? Data(contentsOf: url.deletingLastPathComponent().appending(path: "exportLibrary.db-wal"))
        let plain = try decrypt(encrypted, wal: wal, passphrase: passphrase ?? OneLibraryWriter.databaseKey())
        return try read(plaintext: plain)
    }

    // MARK: - SQLCipher 4 decryption

    /// Decrypts a SQLCipher 4 database (and optionally its write-ahead log) to a plain SQLite
    /// file that SQLite can open without a journal.
    static func decrypt(_ encrypted: Data, wal: Data? = nil, passphrase: String) throws -> Data {
        let bytes = [UInt8](encrypted)
        guard bytes.count >= pageSize, bytes.count % pageSize == 0 else {
            throw OneLibraryReaderError.damaged("the database isn't a whole number of pages")
        }
        let salt = Array(bytes[0..<saltSize])
        let key = try OneLibraryWriter.pbkdf2(password: Array(passphrase.utf8), salt: salt, rounds: 256_000)
        let hmacKey = try OneLibraryWriter.pbkdf2(password: key, salt: salt.map { $0 ^ 0x3A }, rounds: 2)

        var pages: [[UInt8]] = []
        for index in 0..<(bytes.count / pageSize) {
            let page = Array(bytes[(index * pageSize)..<((index + 1) * pageSize)])
            guard let plain = try decryptPage(page, number: index + 1, key: key, hmacKey: hmacKey) else {
                throw OneLibraryReaderError.damaged(index == 0
                    ? "it isn't a rekordbox library, or uses a different key"
                    : "page \(index + 1) failed its integrity check")
            }
            pages.append(plain)
        }
        if let wal {
            applyWAL([UInt8](wal), to: &pages, key: key, hmacKey: hmacKey)
        }

        var out = pages.flatMap { $0 }
        // Switch the header from WAL to rollback-journal mode (bytes 18 and 19), so the
        // copy opens read-only without a -wal or -shm file.
        out[18] = 1
        out[19] = 1
        return Data(out)
    }

    /// One page's plaintext, or `nil` if its HMAC doesn't match.
    private static func decryptPage(_ page: [UInt8], number: Int, key: [UInt8], hmacKey: [UInt8]) throws -> [UInt8]? {
        let offset = number == 1 ? saltSize : 0
        let cipher = Array(page[offset..<(pageSize - reserveSize)])
        let iv = Array(page[(pageSize - reserveSize)..<(pageSize - reserveSize + 16)])
        let mac = Array(page[(pageSize - reserveSize + 16)...])
        guard OneLibraryWriter.hmacSHA512(cipher + iv + PDBWriter.le32(number), key: hmacKey) == mac else {
            return nil
        }
        let plain = try OneLibraryWriter.aesCBC(cipher, key: key, iv: iv, decrypt: true)
        let header: [UInt8] = number == 1 ? Array("SQLite format 3\0".utf8) : []
        return header + plain + [UInt8](repeating: 0, count: reserveSize)
    }

    /// Lays committed WAL frames over `pages`. SQLCipher leaves the WAL and frame headers in
    /// plain text and encrypts each frame's page like a database page. Frames after the last
    /// commit, from an older WAL generation (salt mismatch) or failing their HMAC are ignored.
    private static func applyWAL(_ wal: [UInt8], to pages: inout [[UInt8]], key: [UInt8], hmacKey: [UInt8]) {
        guard wal.count >= walHeaderSize, be32(wal, 8) == pageSize else { return }
        let salts = Array(wal[16..<24])
        var pending: [(number: Int, page: [UInt8])] = []
        var offset = walHeaderSize
        while offset + walFrameHeaderSize + pageSize <= wal.count {
            let number = be32(wal, offset)
            let commitSize = be32(wal, offset + 4)
            guard Array(wal[(offset + 8)..<(offset + 16)]) == salts, number > 0 else { break }
            let encrypted = Array(wal[(offset + walFrameHeaderSize)..<(offset + walFrameHeaderSize + pageSize)])
            guard let plain = try? decryptPage(encrypted, number: number, key: key, hmacKey: hmacKey) else { break }
            pending.append((number, plain))
            if commitSize > 0 {
                for (number, page) in pending {
                    while pages.count < number { pages.append([UInt8](repeating: 0, count: pageSize)) }
                    pages[number - 1] = page
                }
                if pages.count > commitSize { pages.removeLast(pages.count - commitSize) }
                pending.removeAll()
            }
            offset += walFrameHeaderSize + pageSize
        }
    }

    private static func be32(_ bytes: [UInt8], _ offset: Int) -> Int {
        bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
    }

    // MARK: - Reading

    private static let trackSQL = """
        SELECT c.content_id, c.title, a.name, al.name, g.name, k.name, c.bpmx100, c.length, c.path, c.fileSize
        FROM content c
        LEFT JOIN artist a ON a.artist_id = c.artist_id_artist
        LEFT JOIN album al ON al.album_id = c.album_id
        LEFT JOIN genre g ON g.genre_id = c.genre_id
        LEFT JOIN key k ON k.key_id = c.key_id
        ORDER BY c.content_id
        """

    /// Reads tracks and playlists from a decrypted database.
    static func read(plaintext: Data) throws -> USBLibrary {
        let url = FileManager.default.temporaryDirectory.appending(path: "usb-library-\(UUID().uuidString).db")
        try plaintext.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path(percentEncoded: false), &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            defer { sqlite3_close(db) }
            throw OneLibraryReaderError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_close(db) }

        let tracks = try rows(db, trackSQL).map { row in
            USBTrack(id: row.int(0), title: row.text(1), artist: row.text(2), album: row.text(3), genre: row.text(4),
                     key: row.text(5), bpm: Double(row.int(6)) / 100, duration: Double(row.int(7)),
                     path: row.text(8), fileSize: row.int(9))
        }

        var playlists = try rows(db, "SELECT playlist_id, name, playlist_id_parent, attribute FROM playlist ORDER BY playlist_id_parent, sequenceNo")
            .map { row in
                USBPlaylist(id: row.int(0), name: row.text(1), parentID: row.int(2), isFolder: row.int(3) == 1, trackIDs: [])
            }
        var contents: [Int: [Int]] = [:]
        for row in try rows(db, "SELECT playlist_id, content_id FROM playlist_content ORDER BY playlist_id, sequenceNo") {
            contents[row.int(0), default: []].append(row.int(1))
        }
        for index in playlists.indices {
            playlists[index].trackIDs = contents[playlists[index].id] ?? []
        }

        let deviceName = try rows(db, "SELECT deviceName FROM property").first?.text(0) ?? ""
        return USBLibrary(deviceName: deviceName, tracks: tracks, playlists: Self.listOrder(playlists))
    }

    /// Playlists as rekordbox lists them: depth first through folders, folders left out.
    private static func listOrder(_ playlists: [USBPlaylist]) -> [USBPlaylist] {
        let children = Dictionary(grouping: playlists, by: \.parentID)
        var out: [USBPlaylist] = []
        var visited = Set<Int>()
        func walk(_ parent: Int) {
            for playlist in children[parent] ?? [] where visited.insert(playlist.id).inserted {
                if playlist.isFolder {
                    walk(playlist.id)
                } else {
                    out.append(playlist)
                }
            }
        }
        walk(0)
        // Anything whose parent is missing.
        out += playlists.filter { !$0.isFolder && !visited.contains($0.id) }
        return out
    }

    private struct Row {
        let values: [String?]
        let integers: [Int]
        func text(_ column: Int) -> String { values[column] ?? "" }
        func int(_ column: Int) -> Int { integers[column] }
    }

    private static func rows(_ db: OpaquePointer?, _ sql: String) throws -> [Row] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw OneLibraryReaderError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var out: [Row] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let count = sqlite3_column_count(statement)
            out.append(Row(
                values: (0..<count).map { sqlite3_column_text(statement, $0).map { String(cString: $0) } },
                integers: (0..<count).map { Int(sqlite3_column_int64(statement, $0)) }
            ))
        }
        return out
    }
}
