////
// Created for Scrubber on 12/17/26
//
// Swift port of the writer half of Export_py/pdbtool.py: builds export.pdb and
// exportExt.pdb (DeviceSQL, as read by CDJ/XDJ players) from a `RekordboxLibrary`.
//
// File layout (little-endian): 4096-byte pages. Page 0 is the file header with one pointer
// per table. Every table is [index page][data page(s)][empty "candidate" page]. Data pages
// hold rows from the top and a row index growing down from the end (groups of 16 rows,
// 36 bytes per full group, with a presence bitmask). Rows start on 4-byte boundaries, and
// so do UTF-16 strings.
//
// As with the Python original: the layout comes from community reverse-engineering plus
// comparison with real exports, and has not been tested on CDJ/XDJ hardware.

import Foundation

nonisolated enum PDBWriterError: LocalizedError {
    case rowTooLarge(Int, Int)

    var errorDescription: String? {
        switch self {
        case .rowTooLarge(let row, let size): "Row \(row) is too large for one page (\(size) bytes)."
        }
    }
}

nonisolated enum PDBWriter {
    static let pageSize = 4096
    private static let pageHeaderSize = 0x28
    private static let heapCapacity = pageSize - pageHeaderSize      // 4056

    // MARK: - Public

    /// export.pdb: tracks, artists, albums, playlists, etc.
    static func exportPDB(_ library: RekordboxLibrary) throws -> Data {
        var library = library
        try library.finalize()
        let resolved = library.resolve()
        let byId = RekordboxResolved.byId

        let trackRows: [Row] = library.tracks.map { track in { shift in encodeTrack(track, resolved, shift: shift) } }
        let playlistNodes = library.playlists.sorted { $0.id < $1.id }
        var playlistEntries: [Row] = []
        for playlist in playlistNodes where !playlist.isFolder {
            for (index, trackId) in playlist.trackIds.enumerated() {
                playlistEntries.append(fixed(u32s: [index + 1, trackId, playlist.id]))
            }
        }
        var historyEntries: [Row] = []
        for session in library.history {
            for (index, trackId) in session.trackIds.enumerated() {
                historyEntries.append(fixed(u32s: [trackId, session.id, index + 1]))
            }
        }
        let albums = resolved.albums.sorted { $0.value < $1.value }
        let p = library.properties

        let tables = [
            Table(type: 0, rows: trackRows, active: true),
            Table(type: 1, rows: byId(resolved.genres).map { idName($0.id, $0.name) }),
            Table(type: 2, rows: byId(resolved.artists).map { artist($0.id, $0.name) }),
            Table(type: 3, rows: albums.map { album($0.value, resolved.artists[$0.key.artist] ?? 0, $0.key.name) }),
            Table(type: 4, rows: byId(resolved.labels).map { idName($0.id, $0.name) }),
            Table(type: 5, rows: byId(resolved.keys).map { key($0.id, $0.name) }),
            Table(type: 6, rows: byId(resolved.colors).map { color($0.id, $0.name) }),
            Table(type: 7, rows: playlistNodes.map(playlistNode), active: true),
            Table(type: 8, rows: playlistEntries, active: true),
            Table(type: 9), Table(type: 10),
            Table(type: 11, rows: library.history.sorted { $0.id < $1.id }.map { idName($0.id, $0.name) }, active: true),
            Table(type: 12, rows: historyEntries, active: true),
            Table(type: 13, rows: byId(resolved.images).map { idName($0.id, $0.name) }),
            Table(type: 14), Table(type: 15),
            Table(type: 16, rows: RekordboxConstants.pdbColumns.map { column($0.id, $0.kind, $0.name) }),
            Table(type: 17, rows: RekordboxConstants.pdbTable17Rows.map { hex in { _ in bytes(hex: hex) } }),
            Table(type: 18, rows: RekordboxConstants.pdbTable18Rows.map { hex in { _ in bytes(hex: hex) } }),
            Table(type: 19, rows: [properties(library.tracks.count, p.createdDate, p.dbVersion, p.deviceName)], active: true),
        ]
        return Data(try assemble(tables, headerUnknown: 1))
    }

    /// exportExt.pdb: My Tag categories, tags and which tracks carry them.
    static func exportExtPDB(_ library: RekordboxLibrary) throws -> Data {
        var library = library
        try library.finalize()
        var tagRows: [Row] = []
        for category in library.tagCategories {
            tagRows.append(tag(parent: 0, position: category.position, id: category.id, name: category.name, isCategory: true))
        }
        for category in library.tagCategories {
            for t in category.tags {
                tagRows.append(tag(parent: category.id, position: t.position, id: t.id, name: t.name, isCategory: false))
            }
        }
        var tagIds: [String: Int] = [:]
        for category in library.tagCategories {
            for t in category.tags { tagIds["\(category.name)/\(t.name)"] = t.id }
        }
        var links: [Row] = []
        for track in library.tracks {
            for full in track.tags {
                links.append(fixed(u32s: [0, track.id, tagIds[full] ?? 0, 3]))
            }
        }
        var table7 = bytes(hex: RekordboxConstants.extTable7RowTemplate)
        putU32(&table7, 0x18, library.properties.myTagMasterId)
        let table7Row = table7

        var tables = (0..<9).map { Table(type: $0) }
        tables[3] = Table(type: 3, rows: tagRows, active: true)
        tables[4] = Table(type: 4, rows: links, active: true)
        tables[7] = Table(type: 7, rows: [{ _ in table7Row }])
        return Data(try assemble(tables, headerUnknown: 4))
    }

    // MARK: - Strings

    /// Encodes a DeviceSQL string: short ASCII, long ASCII, or UTF-16LE.
    static func deviceString(_ s: String) -> [UInt8] {
        if s.unicodeScalars.allSatisfy(\.isASCII) {
            let b = Array(s.utf8)
            if b.count <= 126 {
                return [UInt8(((b.count + 1) << 1) | 1)] + b
            }
            return [0x40] + le16(b.count + 4) + [0] + b
        }
        var u: [UInt8] = []
        for unit in s.utf16 { u += le16(Int(unit)) }
        return [0x90] + le16(u.count + 4) + [0] + u
    }

    // MARK: - Rows

    /// A row encoder. `shift` is the row's slot in its page × 32, which a few row types embed.
    typealias Row = (_ shift: Int) -> [UInt8]

    private struct Table {
        let type: Int
        var rows: [Row] = []
        var active = false
    }

    private static func align4(_ n: Int) -> Int { (n + 3) & ~3 }

    private static func padded(_ b: [UInt8], to size: Int) -> [UInt8] {
        b + [UInt8](repeating: 0, count: max(0, size - b.count))
    }

    private static func al4(_ b: [UInt8]) -> [UInt8] { padded(b, to: align4(b.count)) }

    /// Row size rule observed for rows with a trailing name string (artists, albums, tags).
    private static func rowSize(end: Int, utf16: Bool) -> Int {
        if utf16 { return align4(end) + 4 }
        return end + [8, 7, 6, 9][end % 4]
    }

    private static func idName(_ id: Int, _ name: String) -> Row {
        { _ in al4(le32(id) + deviceString(name)) }
    }

    private static func key(_ id: Int, _ name: String) -> Row {
        { _ in al4(le32(id) + le32(id) + deviceString(name)) }
    }

    private static func artist(_ id: Int, _ name: String) -> Row {
        { shift in
            let ds = deviceString(name)
            let utf16 = ds[0] == 0x90
            let b = le16(0x60) + le16(shift) + le32(id) + [3, utf16 ? 12 : 10] + (utf16 ? [0, 0] : []) + ds
            return padded(b, to: rowSize(end: b.count, utf16: utf16))
        }
    }

    private static func album(_ id: Int, _ artistId: Int, _ name: String) -> Row {
        { shift in
            let ds = deviceString(name)
            let utf16 = ds[0] == 0x90
            let head = le16(0x80) + le16(shift) + le32(0) + le32(artistId) + le32(id) + le32(0)
            let b = head + [3, utf16 ? 24 : 22] + (utf16 ? [0, 0] : []) + ds
            return padded(b, to: rowSize(end: b.count, utf16: utf16))
        }
    }

    private static func color(_ id: Int, _ name: String) -> Row {
        { _ in al4([0, 0, 0, 0, UInt8(id & 0xFF)] + le16(id) + [0] + deviceString(name)) }
    }

    private static func fixed(u32s values: [Int]) -> Row {
        let b = values.flatMap(le32)
        return { _ in b }
    }

    private static func playlistNode(_ playlist: RekordboxPlaylist) -> Row {
        { _ in
            al4(le32(playlist.parentId) + le32(0) + le32(playlist.sequence) + le32(playlist.id)
                + le32(playlist.isFolder ? 1 : 0) + deviceString(playlist.name))
        }
    }

    private static func column(_ id: Int, _ kind: Int, _ name: String) -> Row {
        { _ in al4(le16(id) + le16(kind) + deviceString(name)) }
    }

    private static func properties(_ contents: Int, _ date: String, _ version: String, _ device: String) -> Row {
        { shift in
            var b = le16(0x0280) + le16(shift) + le32(contents) + le32(0) + deviceString(date)
            let p = b.count
            let v = deviceString(version), d = deviceString(device)
            b += [UInt8(truncatingIfNeeded: p + 2), UInt8(truncatingIfNeeded: p + 2 + v.count)] + v + d
            return padded(b, to: rowSize(end: b.count, utf16: false))
        }
    }

    private static func tag(parent: Int, position: Int, id: Int, name: String, isCategory: Bool) -> Row {
        { shift in
            let ds = deviceString(name)
            let utf16 = ds[0] == 0x90
            let ofs = utf16 ? 32 : 31
            let head = le16(0x0680) + le16(shift) + [UInt8](repeating: 0, count: 8)
                + le32(parent) + le32(position) + le32(id) + le32(isCategory ? 0x0100_0000 : 0)
            let body = (utf16 ? [0] : []) + ds
            let b = head + [3, UInt8(ofs), UInt8(truncatingIfNeeded: ofs + ds.count)] + body + deviceString("")
            return padded(b, to: rowSize(end: b.count, utf16: utf16))
        }
    }

    /// One track row: a 0x88-byte fixed block (ending in 21 string offsets) then the strings.
    private static func encodeTrack(_ t: RekordboxTrack, _ r: RekordboxResolved, shift: Int) -> [UInt8] {
        func count(_ n: Int) -> String { n != 0 ? String(n) : "" }
        let strings = [
            t.isrc, t.kuvoComment, count(t.informationUpdateCount), count(t.analysisUpdateCount),
            count(t.cueUpdateCount), "", t.kuvoDeliver ? "ON" : "", t.hotCueAutoload ? "ON" : "",
            "", "", t.dateCreated, t.releaseDate, t.subtitle, "", t.analyzePath, t.dateAdded,
            t.comment, t.title, "", t.filename, t.filePath,
        ]
        let albumKey = RekordboxResolved.AlbumKey(name: t.album, artist: t.albumArtist)
        var fixedBlock = le16(0x24) + le16(shift)
        fixedBlock += [t.contentLink, t.sampleRate, r.artists[t.composer] ?? 0, t.fileSize, t.masterContentId].flatMap(le32)
        fixedBlock += le16(t.masterDbId & 0xFFFF) + le16((t.masterDbId >> 16) & 0xFFFF)
        fixedBlock += [
            r.images[t.artworkPath] ?? 0, r.keys[t.key] ?? 0, r.artists[t.originalArtist] ?? 0,
            r.labels[t.label] ?? 0, r.artists[t.remixer] ?? 0, t.bitrate, t.trackNumber,
            Int((t.bpm * 100).rounded(.toNearestOrEven)), r.genres[t.genre] ?? 0, r.albums[albumKey] ?? 0,
            r.artists[t.artist] ?? 0, t.id,
        ].flatMap(le32)
        fixedBlock += [t.discNumber, t.playCount, t.year, t.bitDepth, t.duration, t.analysedBits].flatMap(le16)
        fixedBlock += [UInt8(truncatingIfNeeded: r.colors[t.color] ?? 0), UInt8(truncatingIfNeeded: t.rating)]
        fixedBlock += le16(t.fileType.code) + le16(3)

        var offsets: [Int] = []
        var blob: [UInt8] = []
        var position = 0x88
        for s in strings {
            let sb = deviceString(s)
            if sb[0] == 0x90, position % 4 != 0 {
                let pad = 4 - position % 4
                blob += [UInt8](repeating: 0, count: pad)
                position += pad
            }
            offsets.append(position)
            blob += sb
            position += sb.count
        }
        let row = fixedBlock + offsets.flatMap(le16) + blob
        return padded(row, to: align4(row.count)) + [UInt8](repeating: 0, count: 44)
    }

    // MARK: - Pages

    private static func indexBytes(_ n: Int) -> Int {
        guard n > 0 else { return 0 }
        let g = (n - 1) / 16
        return 36 * g + 4 + 2 * (n - 16 * g)
    }

    /// Groups rows into pages, filling each page's heap as far as it goes.
    private static func paginate(_ sizes: [Int]) throws -> [[Int]] {
        var pages: [[Int]] = []
        var current: [Int] = []
        var used = 0
        for (i, size) in sizes.enumerated() {
            if size + indexBytes(1) > heapCapacity {
                throw PDBWriterError.rowTooLarge(i, size)
            }
            if !current.isEmpty, used + size + indexBytes(current.count + 1) > heapCapacity {
                pages.append(current)
                current = []
                used = 0
            }
            current.append(i)
            used += size
        }
        if !current.isEmpty { pages.append(current) }
        return pages
    }

    private static func dataPage(_ pageNo: Int, type: Int, next: Int, sequence: Int, rows: [[UInt8]]) -> [UInt8] {
        let n = rows.count
        var buf = [UInt8](repeating: 0, count: pageSize)
        var heap: [UInt8] = []
        var offsets: [Int] = []
        for row in rows {
            offsets.append(heap.count)
            heap += row
        }
        let used = heap.count
        put(&buf, 0, [0, pageNo, type, next, sequence].flatMap(le32))
        let packed = n | (n << 13)
        put(&buf, 0x18, [UInt8(packed & 0xFF), UInt8((packed >> 8) & 0xFF), UInt8((packed >> 16) & 0xFF)])
        buf[0x1B] = 0x24
        put(&buf, 0x1C, [heapCapacity - used - indexBytes(n), used, n, 0, 0, 0].flatMap(le16))
        put(&buf, pageHeaderSize, heap)
        for g in 0..<((n + 15) / 16) {
            let base = pageSize - 36 * g
            let count = min(16, n - 16 * g)
            let mask = (1 << count) - 1
            put(&buf, base - 4, le16(mask) + le16(mask))
            for r in 0..<count {
                put(&buf, base - 6 - 2 * r, le16(offsets[16 * g + r]))
            }
        }
        return buf
    }

    private static func indexPage(_ pageNo: Int, type: Int, next: Int, sequence: Int, firstData: Int?, entries: [Int]) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: pageSize)
        put(&buf, 0, [0, pageNo, type, next, sequence].flatMap(le32))
        buf[0x1B] = 0x64
        let n = entries.count
        put(&buf, 0x1C, [0, 0, 0x1FFF, 0x1FFF, 0x3EC, n].flatMap(le16))
        let hi = n > 1 ? n - 1 : 0x1FFF
        var words = [pageNo, firstData ?? 0x03FF_FFFF, 0x03FF_FFFF, 0, (hi << 16) | n]
        words += entries.map { $0 << 3 }
        words += [Int](repeating: 0x1FFF_FFF8, count: 1004 - n)
        words += [Int](repeating: 0, count: 5)
        put(&buf, pageHeaderSize, words.flatMap(le32))
        return buf
    }

    /// Lays out the tables into a complete .pdb file image.
    private static func assemble(_ tables: [Table], headerUnknown: Int) throws -> [UInt8] {
        var pages: [[UInt8]] = [[]]          // page 0 is filled in last
        var pointers: [[Int]] = []
        var sequence = 2
        for table in tables.sorted(by: { $0.type < $1.type }) {
            let sizes = table.rows.map { $0(0).count }
            let groups = try paginate(sizes)
            let indexNo = pages.count
            let dataNos = groups.indices.map { indexNo + 1 + $0 }
            let candidate = indexNo + 1 + groups.count
            let firstData = dataNos.first
            pages.append([])                 // placeholder for the index page
            var lastSequence = 1
            for (gi, group) in groups.enumerated() {
                let rows = group.enumerated().map { slot, i in table.rows[i](slot * 32) }
                let next = gi + 1 < groups.count ? dataNos[gi + 1] : candidate
                pages.append(dataPage(dataNos[gi], type: table.type, next: next, sequence: sequence, rows: rows))
                lastSequence = sequence
                sequence += 1
            }
            pages.append([UInt8](repeating: 0, count: pageSize))   // empty candidate page
            // One index page holds at most 1004 entries; past that the layout is unknown, so
            // (like the Python) write an empty index. The page chain is still complete.
            let active = table.active && !groups.isEmpty && groups.count <= 1004
            if groups.isEmpty {
                pages[indexNo] = indexPage(indexNo, type: table.type, next: candidate, sequence: 1, firstData: nil, entries: [])
            } else {
                pages[indexNo] = indexPage(indexNo, type: table.type, next: firstData ?? candidate,
                                           sequence: active ? lastSequence : 1, firstData: firstData,
                                           entries: active ? dataNos : [])
            }
            pointers.append([table.type, candidate, indexNo, dataNos.last ?? indexNo])
        }
        var header = [UInt8](repeating: 0, count: pageSize)
        put(&header, 0, [0, pageSize, tables.count, pages.count, headerUnknown, sequence, 0].flatMap(le32))
        for (i, pointer) in pointers.enumerated() {
            put(&header, 28 + 16 * i, pointer.flatMap(le32))
        }
        pages[0] = header
        return pages.flatMap { $0 }
    }

    // MARK: - Byte helpers

    static func le16(_ v: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)]
    }

    static func le32(_ v: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8),
         UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 24)]
    }

    private static func put(_ buf: inout [UInt8], _ offset: Int, _ bytes: [UInt8]) {
        buf.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }

    private static func putU32(_ buf: inout [UInt8], _ offset: Int, _ value: Int) {
        put(&buf, offset, le32(value))
    }

    static func bytes(hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return out
    }
}
