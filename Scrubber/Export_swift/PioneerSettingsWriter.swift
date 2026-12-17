////
// Created for Scrubber on 12/17/26
//
// Writes the player settings files rekordbox puts in {export_root}/PIONEER/:
// DEVSETTING.DAT, DJMMYSETTING.DAT, MYSETTING.DAT and MYSETTING2.DAT.
//
// Every file has the same layout (all integers little-endian):
//     u32  0x60                     length of the three strings below
//     32   brand, NUL-padded        e.g. "PIONEER"
//     32   software, NUL-padded     "rekordbox"
//     32   version, NUL-padded      e.g. "0.001"
//     u32  payload length
//     ...  payload                  the settings themselves
//     u16  CRC-16/XMODEM            of the payload; DJMMYSETTING's covers the whole file before it
//     u16  0
//
// The default payloads are copied from a real rekordbox export, so the players see
// rekordbox's stock settings.

import Foundation

nonisolated struct PioneerSettingsFile: Sendable {
    let fileName: String
    var brand: String
    var software = "rekordbox"
    var version: String
    /// The settings bytes, after the payload length.
    var payload: [UInt8]
    /// Whether the checksum covers the whole file (DJMMYSETTING) or only the payload.
    var checksumCoversHeader = false

    /// The file's bytes.
    func data() -> Data {
        var bytes = PDBWriter.le32(0x60)
        for text in [brand, software, version] {
            bytes += Self.padded(text, to: 32)
        }
        bytes += PDBWriter.le32(payload.count)
        let payloadStart = bytes.count
        bytes += payload
        let crc = CRC16XModem.checksum(checksumCoversHeader ? bytes[...] : bytes[payloadStart...])
        bytes += PDBWriter.le16(Int(crc)) + [0, 0]
        return Data(bytes)
    }

    private static func padded(_ text: String, to length: Int) -> [UInt8] {
        // Leave room for at least one NUL terminator.
        let utf8 = Array(text.utf8.prefix(length - 1))
        return utf8 + [UInt8](repeating: 0, count: length - utf8.count)
    }
}

nonisolated enum PioneerSettingsWriter {
    static let deviceSettings = PioneerSettingsFile(
        fileName: "DEVSETTING.DAT", brand: "PIONEER DJ", version: "7.2.19",
        payload: PDBWriter.bytes(hex: "7856341201000000010101010101010101000000000000000000000000000000"))

    static let mixerSettings = PioneerSettingsFile(
        fileName: "DJMMYSETTING.DAT", brand: "PioneerDJ", version: "1.000",
        payload: PDBWriter.bytes(hex: "78563412010000002000000081828080818180818080858280808284818100000000000000000000000000000000000000000000"),
        checksumCoversHeader: true)

    static let playerSettings = PioneerSettingsFile(
        fileName: "MYSETTING.DAT", brand: "PIONEER", version: "0.001",
        payload: PDBWriter.bytes(hex: "78563412020000008183818881018281810101018280808180818000008100008181818081800000"))

    static let playerSettings2 = PioneerSettingsFile(
        fileName: "MYSETTING2.DAT", brand: "PIONEER", version: "0.001",
        payload: PDBWriter.bytes(hex: "81808383818080000000808185000000000000000000000000000000000000000000000000000000"))

    static let defaults = [deviceSettings, mixerSettings, playerSettings, playerSettings2]

    /// Writes `files` into `{root}/PIONEER/`, replacing any that are there.
    static func write(_ files: [PioneerSettingsFile] = defaults, toExportRoot root: URL) throws {
        let pioneer = root.appending(path: "PIONEER", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: pioneer, withIntermediateDirectories: true)
        for file in files {
            try file.data().write(to: pioneer.appending(path: file.fileName), options: .atomic)
        }
    }
}

/// CRC-16/XMODEM: polynomial 0x1021, initial value 0, no reflection.
nonisolated enum CRC16XModem {
    static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }
}
