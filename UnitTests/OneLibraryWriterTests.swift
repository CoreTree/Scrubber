////
// Created for Scrubber on 12/17/26
//
// exportLibrary.db / exportSyncCore.db: the SQLite contents, the SQLCipher 4 encryption (checked
// by decrypting with an independent implementation in TestSupport) and the key.

import Foundation
import Testing
@testable import Scrubber

@Suite("OneLibrary writer")
struct OneLibraryWriterTests {
    @Test func keyDecodesToKnownPassphrase() throws {
        let key = try OneLibraryWriter.databaseKey()
        #expect(key.count == 64)
        // A hash rather than the key itself, so the passphrase isn't written out in the tests.
        #expect(TestSupport.sha256(Data(key.utf8)) == "1226445ceceabd206daf103ef3bd1a0ec5ac4a328651f75728b854898f4ceac8")
    }

    @Test func base85MatchesPython() throws {
        // base64.b85encode(b"Scrubber!") in Python.
        let decoded = try #require(OneLibraryWriter.base85Decode("Q)6;<Vq#@-Ap"))
        #expect(String(decoding: decoded, as: UTF8.self) == "Scrubber!")
        #expect(OneLibraryWriter.base85Decode("\"bad\"") == nil)
    }

    @Test func plaintextDatabaseContents() throws {
        let plain = try OneLibraryWriter.plaintextDatabase(TestSupport.fixtureLibrary())
        #expect(plain.count % 4096 == 0)
        #expect(plain[20] == 80)   // bytes reserved per page for SQLCipher's IV and HMAC

        #expect(try TestSupport.query(plain, "SELECT count(*) FROM content") == [["40"]])
        #expect(try TestSupport.query(plain, "SELECT count(*) FROM playlist") == [["3"]])
        #expect(try TestSupport.query(plain, "SELECT content_id FROM playlist_content WHERE playlist_id = 2 ORDER BY sequenceNo")
                == [["3"], ["6"], ["9"], ["3"]])
        #expect(try TestSupport.query(plain, "SELECT attribute, playlist_id_parent FROM playlist WHERE playlist_id = 2") == [["0", "1"]])
        #expect(try TestSupport.query(plain, "SELECT attribute FROM playlist WHERE playlist_id = 1") == [["1"]])
        #expect(try TestSupport.query(plain, "SELECT count(*) FROM history_content") == [["2"]])

        // A track's columns and their SQLite types.
        let row = try TestSupport.query(plain, """
            SELECT title, bpmx100, typeof(bpmx100), length, fileType, path, analysisDataFilePath, titleForSearch
            FROM content WHERE content_id = 21
            """)
        #expect(row == [["Ünïcödé Tïtle 7", "12175", "integer", "187", "5",
                         "/Contents/坂本龍一/Album 2/Track 7.wav", "/PIONEER/USBANLZ/P015/00000015/ANLZ0000.DAT", ""]])

        let property = try TestSupport.query(plain, "SELECT deviceName, dbVersion, numberOfContents, createdDate, appName, appVersion FROM property")
        #expect(property == [["TESTUSB", "1000", "40", "2026-12-17", "rekordbox", "70300"]])

        #expect(try TestSupport.query(plain, "SELECT count(*) FROM menuItem") == [["\(RekordboxConstants.oneLibraryMenuItems.count)"]])
        #expect(try TestSupport.query(plain, "PRAGMA integrity_check") == [["ok"]])
    }

    @Test func encryptionRoundTrips() throws {
        let plain = try OneLibraryWriter.plaintextDatabase(TestSupport.fixtureLibrary())
        let key = try OneLibraryWriter.databaseKey()
        let encrypted = try OneLibraryWriter.encrypt(plain, passphrase: key)
        #expect(encrypted.count == plain.count)
        #expect(!encrypted.starts(with: Data("SQLite format 3".utf8)))

        let decrypted = try TestSupport.decryptSQLCipher(encrypted, passphrase: key)
        // Everything except the reserved bytes at the end of each page comes back unchanged.
        for page in 0..<(plain.count / 4096) {
            let range = (page * 4096)..<((page + 1) * 4096 - 80)
            #expect(decrypted[range] == plain[range], "page \(page + 1)")
        }
        #expect(try TestSupport.query(decrypted, "SELECT count(*) FROM content") == [["40"]])
    }

    @Test func eachEncryptionUsesFreshSaltAndIVs() throws {
        let plain = try OneLibraryWriter.plaintextDatabase(TestSupport.fixtureLibrary())
        let a = try OneLibraryWriter.encrypt(plain, passphrase: "test")
        let b = try OneLibraryWriter.encrypt(plain, passphrase: "test")
        #expect(a.prefix(16) != b.prefix(16))
        #expect(a != b)
    }

    @Test func wrongPassphraseFailsHMAC() throws {
        let plain = try OneLibraryWriter.plaintextDatabase(TestSupport.fixtureLibrary())
        let encrypted = try OneLibraryWriter.encrypt(plain, passphrase: "right")
        #expect(throws: TestSupport.DecryptError.self) {
            try TestSupport.decryptSQLCipher(encrypted, passphrase: "wrong")
        }
    }

    @Test func rejectsPartialPages() {
        #expect(throws: OneLibraryWriterError.self) {
            try OneLibraryWriter.encrypt(Data(count: 100), passphrase: "x")
        }
    }

    @Test func writeCreatesEncryptedFile() throws {
        let folder = try TestSupport.temporaryFolder()
        defer { TestSupport.remove(folder) }
        let url = folder.appending(path: "exportLibrary.db")
        try OneLibraryWriter.write(TestSupport.fixtureLibrary(), to: url)
        let data = try Data(contentsOf: url)
        #expect(data.count % 4096 == 0)
        let decrypted = try TestSupport.decryptSQLCipher(data, passphrase: OneLibraryWriter.databaseKey())
        #expect(try TestSupport.query(decrypted, "SELECT name FROM playlist ORDER BY playlist_id") == [["Folder"], ["Warm Up"], ["Peak"]])
    }
}
