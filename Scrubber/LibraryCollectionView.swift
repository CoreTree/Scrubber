//// 
// Created for Scrubber on 12/14/26
// 

import SwiftData
import SwiftUI

/// The Collection screen: a dense track list. Rows and columns are laid out with 1pt
/// spacing over a black background, so the gaps show through as thin black separator lines.
struct LibraryCollectionView: View {
    /// Every track in the collection, sorted by artist and then title.
    @Query(sort: [SortDescriptor(\BrowserTrack.artist), SortDescriptor(\BrowserTrack.title)])
    private var tracks: [BrowserTrack]
    @State private var selection: BrowserTrack.ID?
    /// The track whose details are open. Setting it pushes `SongDetailView`.
    @State private var editingTrack: BrowserTrack?
    
    var body: some View {
        VStack(spacing: 0) {
            Text("Collection (\(tracks.count) Tracks)")
                .font(.system(size: 11))
                .foregroundStyle(BrowserTheme.text)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .background(BrowserTheme.headerBackground)
            
            ScrollView {
                LazyVStack(spacing: 1, pinnedViews: .sectionHeaders) {
                    Section {
                        ForEach(tracks) { track in
                            TrackRow(track: track, isSelected: selection == track.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    selection = track.id
                                    editingTrack = track
                                }
                        }
                    } header: {
                        TrackHeaderRow()
                    }
                }
                .background(BrowserTheme.separator)
            }
            .background(BrowserTheme.rowBackground)
        }
        .background(BrowserTheme.separator)
        // Tapping a row opens its details in the surrounding NavigationStack.
        .navigationDestination(item: $editingTrack) { track in
            SongDetailView(track: track)
        }
    }
}

// MARK: - Styling

/// Colours for the dense, dark track table.
enum BrowserTheme {
    static let rowBackground = Color(white: 0.09)
    static let headerBackground = Color(white: 0.14)
    static let separator = Color.black
    static let selection = Color(red: 0.24, green: 0.42, blue: 0.88)
    static let text = Color(white: 0.85)
    static let secondaryText = Color(white: 0.6)
    static let rowHeight: CGFloat = 18
}

/// The columns in the track table, in display order.
enum TrackColumn: CaseIterable {
    case title, artist, album, genre, bpm, time, key
    
    var label: String {
        switch self {
        case .title:  "Track Title"
        case .artist: "Artist"
        case .album:  "Album"
        case .genre:  "Genre"
        case .bpm:    "BPM"
        case .time:   "Time"
        case .key:    "Key"
        }
    }
    
    /// Fixed width, or `nil` for columns that share the remaining space.
    var width: CGFloat? {
        switch self {
        case .title, .artist, .album: nil
        case .genre:  110
        case .bpm:    52
        case .time:   44
        // Wide enough for the longest musical names, e.g. "F♯ minor".
        case .key:    72
        }
    }
    
    var alignment: Alignment {
        switch self {
        case .bpm, .time: .trailing
        default: .leading
        }
    }
    
    func value(for track: BrowserTrack) -> String {
        switch self {
        case .title:  track.title
        case .artist: track.artist
        case .album:  track.album
        case .genre:  track.genre
        // Tracks added from the waveform view have no BPM yet (0), so leave the cell blank.
        case .bpm:    track.bpm > 0 ? String(format: "%.2f", track.bpm) : ""
        case .time:
            String(format: "%02d:%02d", Int(track.duration) / 60, Int(track.duration) % 60)
        // The key is stored as a Camelot code ("7A"); show its musical name ("D minor") like
        // Song Details does. Anything that isn't a Camelot code is shown as typed.
        case .key:    MusicalKey(camelot: track.key)?.name ?? track.key
        }
    }
}

private extension View {
    /// Sizes and pads a cell to match its column.
    func trackCell(_ column: TrackColumn) -> some View {
        self
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 4)
            .frame(minWidth: column.width ?? 0,
                   maxWidth: column.width ?? .infinity,
                   maxHeight: .infinity,
                   alignment: column.alignment)
    }
}

struct TrackHeaderRow: View {
    var body: some View {
        HStack(spacing: 1) {
            ForEach(TrackColumn.allCases, id: \.self) { column in
                Text(column.label)
                    .trackCell(column)
                    .background(BrowserTheme.headerBackground)
            }
        }
        .frame(height: BrowserTheme.rowHeight)
        .background(BrowserTheme.separator)
        .font(.system(size: 11))
        .foregroundStyle(BrowserTheme.secondaryText)
    }
}

struct TrackRow: View {
    let track: BrowserTrack
    let isSelected: Bool
    
    var body: some View {
        HStack(spacing: 1) {
            ForEach(TrackColumn.allCases, id: \.self) { column in
                Text(column.value(for: track))
                    .trackCell(column)
                    .background(isSelected ? BrowserTheme.selection : BrowserTheme.rowBackground)
            }
        }
        .frame(height: BrowserTheme.rowHeight)
        .background(BrowserTheme.separator)
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(isSelected ? Color.white : BrowserTheme.text)
    }
}

#Preview {
    LibraryCollectionView()
        .modelContainer(BrowserTrack.previewContainer())
}
