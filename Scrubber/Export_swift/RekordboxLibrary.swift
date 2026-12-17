////
// Created for Scrubber on 12/17/26
//
// Swift port of Export_py/rblib.py: a neutral description of a rekordbox device library,
// shared by the export.pdb / exportExt.pdb writer and the exportLibrary.db writer. Both
// writers call `finalize()` and `resolve()`, so one library produces databases whose ids
// agree (rekordbox uses one id space across the PDB files and the OneLibrary database).
//
// Not ported: JSON loading/saving, pinned ids (only needed when round-tripping an existing
// export), and the CLI edit commands.

import Foundation

nonisolated enum RekordboxLibraryError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): message
        }
    }
}

/// Audio file types rekordbox understands, with their database codes.
nonisolated enum RekordboxFileType: String, Sendable, CaseIterable {
    case mp3 = "MP3", m4a = "M4A", flac = "FLAC", wav = "WAV", aiff = "AIFF"

    var code: Int {
        switch self {
        case .mp3: 1
        case .m4a: 4
        case .flac: 5
        case .wav: 11
        case .aiff: 12
        }
    }

    /// The type for a file extension, or `nil` if rekordbox can't play it.
    init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "mp3": self = .mp3
        case "wav": self = .wav
        case "flac": self = .flac
        case "m4a", "aac", "mp4": self = .m4a
        case "aif", "aiff": self = .aiff
        default: return nil
        }
    }
}

/// One track. Field names and defaults follow `rblib.LibTrack`.
nonisolated struct RekordboxTrack: Sendable {
    var id: Int
    var title = ""
    var subtitle = ""             // "mix name"
    var artist = ""
    var remixer = ""
    var originalArtist = ""
    var composer = ""
    var lyricist = ""
    var album = ""
    var albumArtist = ""
    var genre = ""
    var label = ""
    var key = ""                  // e.g. "Dm", "Abm"
    var color = ""                // one of `RekordboxLibrary.defaultColors`, or ""
    var bpm = 0.0
    var duration = 0              // seconds
    var year = 0
    var trackNumber = 0
    var discNumber = 0
    var rating = 0                // 0-5
    var playCount = 0
    var comment = ""
    var isrc = ""
    var releaseDate = ""
    var dateCreated = ""          // shown as "date added" by players (PDB date_added)
    var dateAdded = ""            // PDB analyze_date
    var filePath = ""             // path on the drive, e.g. /Contents/Artist/Track.wav
    var filename = ""
    var fileSize = 0
    var fileType = RekordboxFileType.wav
    var bitrate = 0
    var bitDepth = 0
    var sampleRate = 44_100
    var analyzePath = ""          // e.g. /PIONEER/USBANLZ/P001/00000001/ANLZ0000.DAT
    var artworkPath = ""
    var masterDbId = 0
    var masterContentId = 0
    var contentLink = 0x0C0700
    var analysedBits = 41
    var hotCueAutoload = true
    var kuvoDeliver = false
    var kuvoComment = ""
    var hasModified = 0
    var cueUpdateCount = 0
    var analysisUpdateCount = 0
    var informationUpdateCount = 0
    var tags: [String] = []       // "Category/Tag"

    init(id: Int) {
        self.id = id
    }
}

nonisolated struct RekordboxPlaylist: Sendable {
    var id: Int
    var name: String
    var parentId = 0
    var isFolder = false
    var sequence = 0
    var trackIds: [Int] = []
}

nonisolated struct RekordboxHistory: Sendable {
    var id: Int
    var name: String
    var sequence = 0
    var trackIds: [Int] = []
}

nonisolated struct RekordboxTag: Sendable {
    var name: String
    var id = 0
    var position = -1
}

nonisolated struct RekordboxTagCategory: Sendable {
    var name: String
    var id = 0
    var position = -1
    var tags: [RekordboxTag] = []
}

/// `rblib`'s `properties` dictionary, with its defaults.
nonisolated struct RekordboxProperties: Sendable {
    var createdDate = ""
    var deviceName = ""
    var dbVersion = "1000"
    var appName = "rekordbox"
    var appVersion = "70300"
    var backgroundColorType = 0
    var myTagMasterId = 0
}

/// Entity id tables shared by every writer (`rblib.Resolved`). Each is ordered by id.
nonisolated struct RekordboxResolved: Sendable {
    var artists: [String: Int]
    var albums: [AlbumKey: Int]
    var genres: [String: Int]
    var labels: [String: Int]
    var keys: [String: Int]
    var images: [String: Int]
    var colors: [String: Int]
    var tagIds: [String: Int]

    nonisolated struct AlbumKey: Hashable, Sendable {
        let name: String
        let artist: String
    }

    /// `(name, id)` pairs sorted by id, as the writers emit them.
    static func byId(_ table: [String: Int]) -> [(name: String, id: Int)] {
        table.map { ($0.key, $0.value) }.sorted { $0.id < $1.id }
    }
}

nonisolated struct RekordboxLibrary: Sendable {
    /// rekordbox's track colours, ids 1-8 in this order.
    static let defaultColors = ["Pink", "Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple"]

    /// rekordbox's stock My Tag layout (as found in a real export).
    static let defaultTags: [(String, [String])] = [
        ("Genre", ["Acid House", "Deep House", "Techno", "Nu Disco", "Electro House", "Bass Music", "Trap"]),
        ("Components", ["Synth", "Vocal", "Beat", "Sub Bass", "Percussion", "Piano", "Dark", "Upper"]),
        ("Situation", ["Main Floor", "Second Floor", "Lounge", "Mid Night", "Morning", "Build up",
                       "Peak Time", "Build down"]),
        ("Untitled Column", ["My Comment"]),
    ]

    var tracks: [RekordboxTrack] = []
    var playlists: [RekordboxPlaylist] = []
    var history: [RekordboxHistory] = []
    var tagCategories: [RekordboxTagCategory] = []
    var properties = RekordboxProperties()

    /// An empty library, with rekordbox's default My Tag categories (`Library.new`).
    static func new(defaultTags: Bool = true) -> RekordboxLibrary {
        var library = RekordboxLibrary()
        if defaultTags {
            library.tagCategories = Self.defaultTags.map { name, tags in
                RekordboxTagCategory(name: name, tags: tags.map { RekordboxTag(name: $0) })
            }
        }
        return library
    }

    // MARK: - Validation / defaults

    /// Validates and fills in everything the writers need. Safe to call twice.
    mutating func finalize(today: Date = Date()) throws {
        var seen = Set<Int>()
        for index in tracks.indices {
            let track = tracks[index]
            guard track.id > 0 else {
                throw RekordboxLibraryError.invalid("track ids must be positive integers (got \(track.id))")
            }
            guard seen.insert(track.id).inserted else {
                throw RekordboxLibraryError.invalid("duplicate track id \(track.id)")
            }
            if !track.color.isEmpty, !Self.defaultColors.contains(track.color) {
                throw RekordboxLibraryError.invalid("track \(track.id): unknown color \(track.color)")
            }
            guard (0...5).contains(track.rating) else {
                throw RekordboxLibraryError.invalid("track \(track.id): rating must be 0-5")
            }
            if track.filename.isEmpty, !track.filePath.isEmpty {
                tracks[index].filename = String(track.filePath.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
            }
            // A track's tags are a set; Python sorts them by code point.
            tracks[index].tags = Array(Set(track.tags)).sorted { Array($0.unicodeScalars.map(\.value)).lexicographicallyPrecedes($1.unicodeScalars.map(\.value)) }
        }
        tracks.sort { $0.id < $1.id }

        if properties.createdDate.isEmpty {
            properties.createdDate = Self.isoDate(today)
        }
        for index in tracks.indices {
            if tracks[index].dateCreated.isEmpty { tracks[index].dateCreated = properties.createdDate }
            if tracks[index].dateAdded.isEmpty { tracks[index].dateAdded = properties.createdDate }
        }

        try finalizeTags()

        var playlistIds = Set<Int>()
        for playlist in playlists {
            guard playlistIds.insert(playlist.id).inserted else {
                throw RekordboxLibraryError.invalid("duplicate playlist id \(playlist.id)")
            }
            for trackId in playlist.trackIds where !seen.contains(trackId) {
                throw RekordboxLibraryError.invalid("playlist \(playlist.name) references unknown track \(trackId)")
            }
        }
        for playlist in playlists where playlist.parentId != 0 && !playlistIds.contains(playlist.parentId) {
            throw RekordboxLibraryError.invalid("playlist \(playlist.name): unknown parent \(playlist.parentId)")
        }
        for session in history {
            for trackId in session.trackIds where !seen.contains(trackId) {
                throw RekordboxLibraryError.invalid("history \(session.name) references unknown track \(trackId)")
            }
        }
        if properties.myTagMasterId == 0 {
            let seed = "mytag|\(properties.createdDate)|\(tracks.count)"
            properties.myTagMasterId = Int(CRC32.checksum(Array(seed.utf8)) | 0x8000_0000)
        }
    }

    private mutating func finalizeTags() throws {
        // Create any category or tag a track uses that isn't defined yet.
        for track in tracks {
            for full in track.tags {
                guard let slash = full.firstIndex(of: "/") else {
                    throw RekordboxLibraryError.invalid("track \(track.id): tag \(full) must look like 'Category/Tag'")
                }
                let categoryName = String(full[..<slash])
                let tagName = String(full[full.index(after: slash)...])
                if let c = tagCategories.firstIndex(where: { $0.name == categoryName }) {
                    if !tagCategories[c].tags.contains(where: { $0.name == tagName }) {
                        tagCategories[c].tags.append(RekordboxTag(name: tagName))
                    }
                } else {
                    tagCategories.append(RekordboxTagCategory(name: categoryName, tags: [RekordboxTag(name: tagName)]))
                }
            }
        }

        // Categories: position = list index; id = smallest unused id from 1.
        var usedCategoryIds = Set(tagCategories.map(\.id).filter { $0 != 0 })
        for c in tagCategories.indices {
            if tagCategories[c].position < 0 { tagCategories[c].position = c }
            if tagCategories[c].id == 0 {
                let id = (1..<10_000).first { !usedCategoryIds.contains($0) } ?? 0
                tagCategories[c].id = id
                usedCategoryIds.insert(id)
            }
        }

        // Tags: id = crc32("Category/Tag") | 0x10000000, nudged past collisions.
        var usedTagIds = Set(tagCategories.flatMap { $0.tags.map(\.id) }.filter { $0 != 0 })
        for c in tagCategories.indices {
            for t in tagCategories[c].tags.indices {
                if tagCategories[c].tags[t].position < 0 { tagCategories[c].tags[t].position = t }
                if tagCategories[c].tags[t].id == 0 {
                    let seed = "\(tagCategories[c].name)/\(tagCategories[c].tags[t].name)"
                    var id = Int(CRC32.checksum(Array(seed.utf8)) | 0x1000_0000)
                    while usedTagIds.contains(id) {
                        id = (id + 1) & 0xFFFF_FFFF
                        if id == 0 { id = 1 }
                    }
                    tagCategories[c].tags[t].id = id
                    usedTagIds.insert(id)
                }
            }
        }
        // Stable sort, like Python's `list.sort`.
        tagCategories = tagCategories.enumerated()
            .sorted { ($0.element.position, $0.offset) < ($1.element.position, $1.offset) }
            .map(\.element)
    }

    // MARK: - Id resolution

    /// Numbers every artist, album, genre, label, key, image, colour and tag. Ids count up
    /// from 1 in order of first appearance, walking tracks in id order.
    func resolve() -> RekordboxResolved {
        func assign(_ names: [String]) -> [String: Int] {
            var out: [String: Int] = [:]
            for name in names where !name.isEmpty && out[name] == nil {
                out[name] = out.count + 1
            }
            return out
        }
        func firstSeen(_ fields: [KeyPath<RekordboxTrack, String>]) -> [String] {
            var seen: [String] = []
            var seenSet = Set<String>()
            for track in tracks {
                for field in fields {
                    let value = track[keyPath: field]
                    if !value.isEmpty, seenSet.insert(value).inserted {
                        seen.append(value)
                    }
                }
            }
            return seen
        }

        let artists = assign(firstSeen([\.artist, \.remixer, \.originalArtist, \.composer, \.lyricist, \.albumArtist]))
        var albums: [RekordboxResolved.AlbumKey: Int] = [:]
        for track in tracks where !track.album.isEmpty {
            let key = RekordboxResolved.AlbumKey(name: track.album, artist: track.albumArtist)
            if albums[key] == nil { albums[key] = albums.count + 1 }
        }
        var colors: [String: Int] = [:]
        for (index, name) in Self.defaultColors.enumerated() { colors[name] = index + 1 }
        var tagIds: [String: Int] = [:]
        for category in tagCategories {
            for tag in category.tags { tagIds["\(category.name)/\(tag.name)"] = tag.id }
        }
        return RekordboxResolved(
            artists: artists,
            albums: albums,
            genres: assign(firstSeen([\.genre])),
            labels: assign(firstSeen([\.label])),
            keys: assign(firstSeen([\.key])),
            images: assign(firstSeen([\.artworkPath])),
            colors: colors,
            tagIds: tagIds
        )
    }

    /// The analysis path rblib gives a new track (`auto_analyze_path`).
    static func autoAnalyzePath(trackId: Int) -> String {
        let folder = String(format: "P%03X", trackId % 0x1000)
        let track = String(format: "%08X", trackId)
        return "/PIONEER/USBANLZ/\(folder)/\(track)/ANLZ0000.DAT"
    }

    /// "YYYY-MM-DD" in the local time zone, like Python's `date.today().isoformat()`.
    static func isoDate(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// zlib-compatible CRC-32 (`zlib.crc32`).
nonisolated enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1
        }
        return c
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}
