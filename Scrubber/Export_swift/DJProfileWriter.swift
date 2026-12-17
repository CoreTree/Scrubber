////
// Created for Scrubber on 12/17/26
//
// Writes {export_root}/PIONEER/djprofile.nxs, the DJ profile players show for the USB.
//
// Layout (160 bytes):
//     0x00  4    unknown, probably a profile id (no checksum of the file matches it)
//     0x04  u64  big-endian Unix time in milliseconds
//     0x0C  16   zero
//     0x1C  4    unknown, probably a second id
//     0x20  128  DJ name, UTF-8, NUL-padded
//
// The defaults reproduce the profile from a real rekordbox export byte for byte.

import Foundation

nonisolated struct DJProfile: Sendable {
    static let fileName = "djprofile.nxs"
    private static let nameLength = 128

    /// Shown on the players.
    var name = "Austin Bennett"
    /// Milliseconds since 1970, as rekordbox writes it.
    var timestampMs: UInt64 = 1_786_127_447_745
    var profileID: [UInt8] = [0x00, 0x6B, 0x12, 0x67]
    var secondaryID: [UInt8] = [0x44, 0x90, 0x63, 0x60]

    /// The file's bytes.
    func data() -> Data {
        var bytes = Self.fourBytes(profileID)
        bytes += (0..<8).reversed().map { UInt8(truncatingIfNeeded: timestampMs >> ($0 * 8)) }
        bytes += [UInt8](repeating: 0, count: 16)
        bytes += Self.fourBytes(secondaryID)
        bytes += Self.paddedName(name)
        return Data(bytes)
    }

    /// Writes the profile to `{root}/PIONEER/djprofile.nxs`, replacing any that's there.
    func write(toExportRoot root: URL) throws {
        let pioneer = root.appending(path: "PIONEER", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: pioneer, withIntermediateDirectories: true)
        try data().write(to: pioneer.appending(path: Self.fileName), options: .atomic)
    }

    private static func fourBytes(_ id: [UInt8]) -> [UInt8] {
        Array((id + [0, 0, 0, 0]).prefix(4))
    }

    /// The name in UTF-8, cut on a character boundary so at least one NUL follows it.
    private static func paddedName(_ name: String) -> [UInt8] {
        var utf8: [UInt8] = []
        for character in name {
            let next = Array(String(character).utf8)
            guard utf8.count + next.count < nameLength else { break }
            utf8 += next
        }
        return utf8 + [UInt8](repeating: 0, count: nameLength - utf8.count)
    }
}
