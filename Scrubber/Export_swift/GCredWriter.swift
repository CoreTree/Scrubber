////
// Created for Scrubber on 12/17/26
//
// Writes {export_root}/PIONEER/extracted/gcred.dat: one base64 line (48 bytes once decoded)
// ending in CRLF. It looks like an encrypted credential tied to the rekordbox account that
// made the sample export, so it can't be generated. The value isn't kept in source control:
// it's read from Export_swift/Private/gcred.dat, which is git-ignored and bundled with the app.

import Foundation

nonisolated struct GCredFile: Sendable {
    static let fileName = "gcred.dat"

    /// The base64 text, without the line ending.
    var token: String

    /// The token bundled with the app, or `nil` if Private/gcred.dat isn't present.
    static func bundled(in bundle: Bundle = .main) -> GCredFile? {
        guard let url = bundle.url(forResource: fileName, withExtension: nil),
              let text = try? String(contentsOf: url, encoding: .ascii) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : GCredFile(token: token)
    }

    /// The file's bytes: the token and CRLF.
    func data() -> Data {
        Data((token + "\r\n").utf8)
    }

    /// Writes the file to `{root}/PIONEER/extracted/gcred.dat`, replacing any that's there.
    func write(toExportRoot root: URL) throws {
        let folder = root.appending(path: "PIONEER/extracted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data().write(to: folder.appending(path: Self.fileName), options: .atomic)
    }
}
