//// 
// Created for Scrubber on 12/17/26
// 

import Foundation
import SwiftData

/// A named, ordered list of tracks from the collection.
@Model
final class Playlist {
    var name: String
    var createdAt: Date = Date()
    /// Whether the same track can be added more than once.
    var allowsDuplicates: Bool = false
    /// The playlist's slots, in no particular order; use `orderedEntries`. Deleting the playlist
    /// deletes its entries (but not the tracks they point to).
    @Relationship(deleteRule: .cascade, inverse: \PlaylistEntry.playlist)
    var entries: [PlaylistEntry] = []

    init(name: String, allowsDuplicates: Bool = false) {
        self.name = name
        self.allowsDuplicates = allowsDuplicates
    }

    /// Entries in playlist order, skipping any whose track has been removed from the collection.
    var orderedEntries: [PlaylistEntry] {
        entries.filter { $0.track != nil }.sorted { $0.position < $1.position }
    }

    func contains(_ track: BrowserTrack) -> Bool {
        entries.contains { $0.track?.id == track.id }
    }

    /// Whether `track` can be added, given the duplicates setting.
    func canAdd(_ track: BrowserTrack) -> Bool {
        allowsDuplicates || !contains(track)
    }

    /// Adds `track` to the end. Returns `false` if it's already in and duplicates aren't allowed.
    @discardableResult
    func append(_ track: BrowserTrack) -> Bool {
        guard canAdd(track) else { return false }
        let next = (entries.map(\.position).max() ?? -1) + 1
        entries.append(PlaylistEntry(track: track, position: next))
        return true
    }

    /// Removes the entries at `offsets` in `orderedEntries`.
    func remove(atOffsets offsets: IndexSet, in context: ModelContext) {
        let ordered = orderedEntries
        for index in offsets where ordered.indices.contains(index) {
            context.delete(ordered[index])
        }
        renumber(ordered.enumerated().filter { !offsets.contains($0.offset) }.map(\.element))
    }

    /// Moves entries the way `List.onMove` describes.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let ordered = orderedEntries
        let moving = source.compactMap { ordered.indices.contains($0) ? ordered[$0] : nil }
        var remaining = ordered.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        // `destination` counts the moved items too, so shift it past any that were above it.
        let insertAt = min(destination - source.count { $0 < destination }, remaining.count)
        remaining.insert(contentsOf: moving, at: max(0, insertAt))
        renumber(remaining)
    }

    /// A new playlist with the same settings and tracks, in the same order.
    func duplicate(in context: ModelContext) -> Playlist {
        let copy = Playlist(name: "\(name) Copy", allowsDuplicates: allowsDuplicates)
        context.insert(copy)
        for entry in orderedEntries {
            if let track = entry.track {
                copy.entries.append(PlaylistEntry(track: track, position: copy.entries.count))
            }
        }
        return copy
    }

    /// Gives `ordered` consecutive positions 0, 1, 2 …
    private func renumber(_ ordered: [PlaylistEntry]) {
        for (index, entry) in ordered.enumerated() where entry.position != index {
            entry.position = index
        }
    }
}

/// One slot in a playlist. A separate model (rather than a plain list of tracks) so a playlist
/// can keep its own order and hold the same track more than once.
@Model
final class PlaylistEntry {
    var position: Int
    var playlist: Playlist?
    /// Becomes `nil` if the track is deleted from the collection.
    var track: BrowserTrack?

    init(track: BrowserTrack, position: Int) {
        self.track = track
        self.position = position
    }
}
