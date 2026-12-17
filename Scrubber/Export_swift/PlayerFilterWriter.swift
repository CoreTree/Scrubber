////
// Created for Scrubber on 12/17/26
//
// Writes {export_root}/PIONEER/rekordbox/RBFLTR.DAT, the player's saved browse filter
// (the CDJ-3000's "Filter" settings). Big-endian, laid out like the ANLZ files:
//
//     'FMAI'  u32 header length (0x74)  u32 file length  u32 0
//     32  brand, space-padded           "PIONEER DJ"
//     32  model, space-padded           "CDJ-3000"
//     32  firmware, space-padded        "3.22"
//     u32 number of conditions
//     then one section per condition:
//     'FCND'  u32 header length (0x14)  u32 section length
//             u32 condition id  u16 kind  u16 value count  then u32 values
//
// What each condition means isn't documented. In the sample export, condition 6 holds
// 12220...13780, which reads as a BPM range (130 BPM ± 6%) in hundredths of a BPM. Some
// values (e.g. condition 12's) may be ids from the database, so they can point at nothing in
// a new export; the player then just matches nothing for that condition.
// The defaults reproduce the file from a real export byte for byte.

import Foundation

nonisolated struct PlayerFilter: Sendable {
    nonisolated struct Condition: Sendable {
        var id: Int
        var kind: Int
        var values: [Int]
    }

    static let fileName = "RBFLTR.DAT"

    var brand = "PIONEER DJ"
    var model = "CDJ-3000"
    var firmware = "3.22"
    var conditions: [Condition] = [
        Condition(id: 6, kind: 0x06, values: [12_220, 13_780]),
        Condition(id: 12, kind: 0x11, values: [16, 15, 14, 18]),
        Condition(id: 7, kind: 0x00, values: [3, 0]),
        Condition(id: 15, kind: 0x11, values: [0]),
    ]

    /// The file's bytes.
    func data() -> Data {
        let sections = conditions.flatMap { condition in
            let header = AnlzWriter.be32(condition.id) + AnlzWriter.be16(condition.kind)
                + AnlzWriter.be16(condition.values.count)
            let body = condition.values.flatMap(AnlzWriter.be32)
            let headerLength = 12 + header.count
            return Array("FCND".utf8) + AnlzWriter.be32(headerLength)
                + AnlzWriter.be32(headerLength + body.count) + header + body
        }
        var fileHeader: [UInt8] = []
        for text in [brand, model, firmware] {
            fileHeader += Self.spacePadded(text, to: 32)
        }
        fileHeader += AnlzWriter.be32(conditions.count)
        let headerLength = 16 + fileHeader.count
        let bytes = Array("FMAI".utf8) + AnlzWriter.be32(headerLength)
            + AnlzWriter.be32(headerLength + sections.count) + AnlzWriter.be32(0) + fileHeader + sections
        return Data(bytes)
    }

    /// Writes the filter to `{root}/PIONEER/rekordbox/RBFLTR.DAT`, replacing any that's there.
    func write(toExportRoot root: URL) throws {
        let folder = root.appending(path: "PIONEER/rekordbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data().write(to: folder.appending(path: Self.fileName), options: .atomic)
    }

    private static func spacePadded(_ text: String, to length: Int) -> [UInt8] {
        let ascii = Array(text.utf8.prefix(length))
        return ascii + [UInt8](repeating: 0x20, count: length - ascii.count)
    }
}
