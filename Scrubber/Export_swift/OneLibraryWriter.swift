////
// Created for Scrubber on 12/17/26
//
// Swift port of the writer half of Export_py/onelibtool.py: builds the rekordbox
// "OneLibrary" database, exportLibrary.db, from a `RekordboxLibrary`.
//
// exportLibrary.db is a SQLCipher 4 database (default settings). Rather than linking
// SQLCipher, this builds an ordinary SQLite database with the system library, leaving the
// 80 bytes SQLCipher needs at the end of every page, then encrypts each page exactly as
// SQLCipher 4 does:
//   - salt: 16 random bytes, stored in place of the "SQLite format 3" header
//   - key: PBKDF2-HMAC-SHA512(passphrase, salt, 256,000 rounds, 32 bytes)
//   - HMAC key: PBKDF2-HMAC-SHA512(key, salt XOR 0x3a, 2 rounds, 32 bytes)
//   - each page: AES-256-CBC (no padding) with a random IV, then
//     HMAC-SHA512(ciphertext + IV + page number as u32 little-endian)
//   - page layout: [salt (page 1 only)] [ciphertext] [IV 16] [HMAC 64]

import CommonCrypto
import Compression
import Foundation
import SQLite3

nonisolated enum OneLibraryWriterError: LocalizedError {
    case sqlite(String)
    case reserveBytesNotApplied(Int)
    case crypto(String)
    case key

    var errorDescription: String? {
        switch self {
        case .sqlite(let message): "Couldn't build exportLibrary.db: \(message)"
        case .reserveBytesNotApplied(let n): "SQLite didn't reserve space for encryption (got \(n) bytes, needed 80)."
        case .crypto(let message): "Couldn't encrypt exportLibrary.db: \(message)"
        case .key: "Couldn't decode the OneLibrary database key."
        }
    }
}

nonisolated enum OneLibraryWriter {
    private static let pageSize = 4096
    private static let saltSize = 16
    private static let ivSize = 16
    private static let hmacSize = 64
    /// IV + HMAC, at the end of every page.
    private static let reserveSize = ivSize + hmacSize   // 80
    private static let kdfIterations: UInt32 = 256_000

    /// Builds exportLibrary.db at `url`, replacing any existing file.
    static func write(_ library: RekordboxLibrary, to url: URL, passphrase: String? = nil) throws {
        let plain = try plaintextDatabase(library)
        let key = try passphrase ?? databaseKey()
        let encrypted = try encrypt(plain, passphrase: key)
        try encrypted.write(to: url, options: .atomic)
    }

    // MARK: - SQLite

    private enum Value {
        case int(Int)
        case text(String)
    }

    /// The unencrypted database, with 80 reserved bytes per page.
    static func plaintextDatabase(_ library: RekordboxLibrary) throws -> Data {
        var library = library
        try library.finalize()
        let r = library.resolve()
        let p = library.properties

        let url = FileManager.default.temporaryDirectory.appending(path: "onelib-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix))
            }
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path(percentEncoded: false), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db else {
            throw OneLibraryWriterError.sqlite("couldn't create a temporary database")
        }
        var isOpen = true
        defer { if isOpen { sqlite3_close(db) } }

        func fail() -> OneLibraryWriterError { .sqlite(String(cString: sqlite3_errmsg(db))) }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw fail() }
        }
        func insert(_ table: String, _ rows: [[Value]]) throws {
            guard let first = rows.first else { return }
            let sql = "INSERT INTO \(table) VALUES (\(Array(repeating: "?", count: first.count).joined(separator: ",")))"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw fail() }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for row in rows {
                sqlite3_reset(statement)
                for (index, value) in row.enumerated() {
                    let column = Int32(index + 1)
                    switch value {
                    case .int(let n): sqlite3_bind_int64(statement, column, sqlite3_int64(n))
                    case .text(let s): sqlite3_bind_text(statement, column, s, -1, transient)
                    }
                }
                guard sqlite3_step(statement) == SQLITE_DONE else { throw fail() }
            }
        }

        // Leave room for SQLCipher's per-page IV and HMAC. Must be set before the first write.
        var reserve = Int32(reserveSize)
        sqlite3_file_control(db, "main", SQLITE_FCNTL_RESERVE_BYTES, &reserve)
        try exec("PRAGMA page_size = \(pageSize)")
        try exec("PRAGMA journal_mode = WAL")
        for sql in RekordboxConstants.oneLibrarySchema {
            try exec(sql)
        }

        try exec("BEGIN")
        let sortedArtists = RekordboxResolved.byId(r.artists)
        try insert("artist", sortedArtists.map { [.int($0.id), .text($0.name), .text("")] })
        let albums = r.albums.sorted { $0.value < $1.value }
        try insert("album", albums.map {
            [.int($0.value), .text($0.key.name), .int(r.artists[$0.key.artist] ?? 0), .int(0), .int(0), .text("")]
        })
        for (table, values) in [("genre", r.genres), ("label", r.labels), ("key", r.keys), ("color", r.colors), ("image", r.images)] {
            try insert(table, RekordboxResolved.byId(values).map { [.int($0.id), .text($0.name)] })
        }

        try insert("content", library.tracks.map { t in
            let albumKey = RekordboxResolved.AlbumKey(name: t.album, artist: t.albumArtist)
            return [
                .int(t.id), .text(t.title), .text(""), .text(t.subtitle),
                .int(Int((t.bpm * 100).rounded(.toNearestOrEven))), .int(t.duration),
                .int(t.trackNumber), .int(t.discNumber), .int(r.artists[t.artist] ?? 0),
                .int(r.artists[t.remixer] ?? 0), .int(r.artists[t.originalArtist] ?? 0),
                .int(r.artists[t.composer] ?? 0), .int(r.artists[t.lyricist] ?? 0),
                .int(r.albums[albumKey] ?? 0), .int(r.genres[t.genre] ?? 0),
                .int(r.labels[t.label] ?? 0), .int(r.keys[t.key] ?? 0), .int(r.colors[t.color] ?? 0),
                .int(r.images[t.artworkPath] ?? 0), .text(t.comment), .int(t.rating), .int(t.year),
                .text(t.releaseDate), .text(t.dateCreated), .text(t.dateAdded), .text(t.filePath),
                .text(t.filename), .int(t.fileSize), .int(t.fileType.code), .int(t.bitrate),
                .int(t.bitDepth), .int(t.sampleRate), .text(t.isrc), .int(t.playCount),
                .int(t.hotCueAutoload ? 1 : 0), .int(t.kuvoDeliver ? 1 : 0), .text(t.kuvoComment),
                .int(t.masterDbId), .int(t.masterContentId), .text(t.analyzePath), .int(t.analysedBits),
                .int(t.contentLink), .int(t.hasModified), .int(t.cueUpdateCount),
                .int(t.analysisUpdateCount), .int(t.informationUpdateCount),
            ]
        })
        try insert("playlist", library.playlists.map {
            [.int($0.id), .int($0.sequence), .text($0.name), .int(0), .int($0.isFolder ? 1 : 0), .int($0.parentId)]
        })
        try insert("playlist_content", library.playlists.filter { !$0.isFolder }.flatMap { playlist in
            playlist.trackIds.enumerated().map { [.int(playlist.id), .int($0.element), .int($0.offset + 1)] }
        })
        try insert("history", library.history.map { [.int($0.id), .int($0.sequence), .text($0.name), .int(0), .int(0)] })
        try insert("history_content", library.history.flatMap { session in
            session.trackIds.enumerated().map { [.int(session.id), .int($0.element), .int($0.offset + 1)] }
        })
        var myTags: [[Value]] = []
        for category in library.tagCategories {
            myTags.append([.int(category.id), .int(category.position), .text(category.name), .int(1), .int(0)])
            myTags += category.tags.map { [.int($0.id), .int($0.position), .text($0.name), .int(0), .int(category.id)] }
        }
        try insert("myTag", myTags)
        try insert("myTag_content", library.tracks.flatMap { track in
            track.tags.map { [.int(r.tagIds[$0] ?? 0), .int(track.id)] }
        })
        try insert("menuItem", RekordboxConstants.oneLibraryMenuItems.map { [.int($0.0), .int($0.1), .text($0.2)] })
        try insert("category", RekordboxConstants.oneLibraryCategoryRows.map { $0.map(Value.int) })
        try insert("sort", RekordboxConstants.oneLibrarySortRows.map { $0.map(Value.int) })
        try insert("property", [[
            .text(p.deviceName), .text(p.dbVersion), .int(library.tracks.count), .text(p.createdDate),
            .int(p.backgroundColorType), .int(p.myTagMasterId), .text(p.appName), .text(p.appVersion),
        ]])
        try exec("COMMIT")
        try exec("PRAGMA wal_checkpoint(TRUNCATE)")
        sqlite3_close(db)
        isOpen = false

        let data = try Data(contentsOf: url)
        // Header byte 20 holds the reserved bytes per page.
        guard data.count >= 100, data[20] == UInt8(reserveSize) else {
            throw OneLibraryWriterError.reserveBytesNotApplied(data.count >= 100 ? Int(data[20]) : -1)
        }
        return data
    }

    // MARK: - SQLCipher 4 encryption

    /// Encrypts a plaintext SQLite file (4096-byte pages, 80 reserved bytes) as SQLCipher 4.
    static func encrypt(_ plain: Data, passphrase: String, salt: [UInt8]? = nil) throws -> Data {
        guard plain.count % pageSize == 0 else {
            throw OneLibraryWriterError.crypto("database size isn't a whole number of pages")
        }
        let salt = salt ?? randomBytes(saltSize)
        let key = try pbkdf2(password: Array(passphrase.utf8), salt: salt, rounds: kdfIterations)
        let hmacKey = try pbkdf2(password: key, salt: salt.map { $0 ^ 0x3A }, rounds: 2)

        let source = [UInt8](plain)
        var out = [UInt8]()
        out.reserveCapacity(source.count)
        for pageIndex in 0..<(source.count / pageSize) {
            let pageNumber = pageIndex + 1
            let start = pageIndex * pageSize
            // Page 1's first 16 bytes ("SQLite format 3\0") are replaced by the salt.
            let offset = pageNumber == 1 ? saltSize : 0
            let plainPart = Array(source[(start + offset)..<(start + pageSize - reserveSize)])
            let iv = randomBytes(ivSize)
            let cipher = try aesCBC(plainPart, key: key, iv: iv)
            let mac = hmacSHA512(cipher + iv + PDBWriter.le32(pageNumber), key: hmacKey)
            if pageNumber == 1 { out += salt }
            out += cipher + iv + mac
        }
        return Data(out)
    }

    private static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }

    static func pbkdf2(password: [UInt8], salt: [UInt8], rounds: UInt32) throws -> [UInt8] {
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBufferPointer { passwordBytes in
            passwordBytes.withMemoryRebound(to: CChar.self) { passwordChars in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordChars.baseAddress, password.count,
                                     salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), rounds,
                                     &derived, derived.count)
            }
        }
        guard status == kCCSuccess else { throw OneLibraryWriterError.crypto("key derivation failed (\(status))") }
        return derived
    }

    static func aesCBC(_ input: [UInt8], key: [UInt8], iv: [UInt8], decrypt: Bool = false) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        // No options: CBC mode without padding (pages are whole AES blocks).
        let status = CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                             key, key.count, iv, input, input.count, &output, output.count, &moved)
        guard status == kCCSuccess, moved == input.count else {
            throw OneLibraryWriterError.crypto("AES failed (\(status))")
        }
        return output
    }

    static func hmacSHA512(_ data: [UInt8], key: [UInt8]) -> [UInt8] {
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA512), key, key.count, data, data.count, &mac)
        return mac
    }

    // MARK: - Key

    /// The OneLibrary passphrase. Like onelibtool.py (via pyrekordbox), it isn't stored in
    /// plain text: it's base85-decoded, XORed with a short key, then zlib-inflated.
    static func databaseKey() throws -> String {
        let blob = "PN_1dH8$oLJY)16j_RvM6qphWw`476>;C1cWmI#se(PG`j}~xAjlufj?`#0i{;=glh(SkW)y0>n?YEiD`l%t("
        let xorKey = Array("657f48f84c437cc1".utf8)
        guard let decoded = base85Decode(blob) else { throw OneLibraryWriterError.key }
        let xored = decoded.enumerated().map { $0.element ^ xorKey[$0.offset % xorKey.count] }
        guard let inflated = zlibInflate(xored), let key = String(bytes: inflated, encoding: .utf8) else {
            throw OneLibraryWriterError.key
        }
        return key
    }

    /// Python's `base64.b85decode` (RFC 1924 alphabet).
    static func base85Decode(_ text: String) -> [UInt8]? {
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~".utf8)
        var lookup = [Int](repeating: -1, count: 256)
        for (i, c) in alphabet.enumerated() { lookup[Int(c)] = i }
        var chars = Array(text.utf8)
        let padding = (5 - chars.count % 5) % 5
        chars += [UInt8](repeating: UInt8(ascii: "~"), count: padding)
        var out: [UInt8] = []
        for chunk in stride(from: 0, to: chars.count, by: 5) {
            var value: UInt64 = 0
            for c in chars[chunk..<(chunk + 5)] {
                let digit = lookup[Int(c)]
                guard digit >= 0 else { return nil }
                value = value * 85 + UInt64(digit)
            }
            guard value <= UInt64(UInt32.max) else { return nil }
            out += [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
        }
        return Array(out.dropLast(padding))
    }

    /// Inflates a zlib stream (2-byte header + raw deflate + Adler-32).
    private static func zlibInflate(_ data: [UInt8]) -> [UInt8]? {
        guard data.count > 6 else { return nil }
        let deflate = Array(data[2...])          // Compression's ZLIB is raw deflate
        var output = [UInt8](repeating: 0, count: 4096)
        let n = compression_decode_buffer(&output, output.count, deflate, deflate.count, nil, COMPRESSION_ZLIB)
        return n > 0 ? Array(output[..<n]) : nil
    }
}
