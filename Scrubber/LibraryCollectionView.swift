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
    @State private var isImporting = false
    /// A tapped track with no audio file, explained in an alert.
    @State private var unplayableTrack: BrowserTrack?
    @Environment(\.loadInWaveform) private var loadInWaveformAction
    @Environment(\.modelContext) private var modelContext
    /// The saved table setup. Empty until a preference is first changed.
    @Query private var preferences: [CollectionPreferences]

    /// The columns to show, in table order. Every column until the user hides some.
    private var columns: [TrackColumn] {
        preferences.first?.visibleColumns ?? TrackColumn.allCases
    }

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
                            TrackRow(track: track, columns: columns, isSelected: selection == track.id)
                                .contentShape(Rectangle())
                                // Select, showing the Load bar; tap again to deselect.
                                .onTapGesture {
                                    selection = selection == track.id ? nil : track.id
                                }
                                .contextMenu {
                                    Button("Load to Waveform", systemImage: "waveform") {
                                        selection = track.id
                                        loadInWaveform(track)
                                    }
                                    Button("Song Details", systemImage: "info.circle") {
                                        selection = track.id
                                        editingTrack = track
                                    }
                                }
                        }
                    } header: {
                        TrackHeaderRow(columns: columns)
                    }
                }
                .background(BrowserTheme.separator)
            }
            .background(BrowserTheme.rowBackground)

            if let selected = tracks.first(where: { $0.id == selection }) {
                SelectedTrackBar(track: selected) {
                    loadInWaveform(selected)
                } onDetails: {
                    editingTrack = selected
                }
            }
        }
        .background(BrowserTheme.separator)
        // Details open in the surrounding NavigationStack.
        .navigationDestination(item: $editingTrack) { track in
            SongDetailView(track: track)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("Edit") {
                    Section("Columns") {
                        ForEach(TrackColumn.allCases, id: \.self) { column in
                            Toggle(column.label, isOn: visibilityBinding(for: column))
                                // The last visible column can't be turned off.
                                .disabled(columns == [column])
                        }
                    }
                }
                // Stay open so several columns can be toggled in one go.
                .menuActionDismissBehavior(.disabled)
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Import from USB", systemImage: "square.and.arrow.down") { isImporting = true }
            }
        }
        .sheet(isPresented: $isImporting) {
            ImportFromUSBView()
        }
        .noAudioFileAlert(for: $unplayableTrack)
    }

    /// Shows `track` in the waveform view, or explains why it can't.
    private func loadInWaveform(_ track: BrowserTrack) {
        if let request = track.waveformRequest {
            loadInWaveformAction(request)
        } else {
            unplayableTrack = track
        }
    }

    /// Reads and writes whether `column` is shown, saving the change in SwiftData.
    private func visibilityBinding(for column: TrackColumn) -> Binding<Bool> {
        Binding {
            preferences.first?.isVisible(column) ?? true
        } set: { isVisible in
            savedPreferences().setVisible(column, isVisible)
        }
    }

    /// The saved preferences, created on first use.
    private func savedPreferences() -> CollectionPreferences {
        if let existing = preferences.first { return existing }
        let created = CollectionPreferences()
        modelContext.insert(created)
        return created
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
    /// Track rows are tall enough to tap reliably on a phone (2× the original 18 pt).
    static let rowHeight: CGFloat = 36
    /// The column header isn't tapped, so it stays compact.
    static let headerHeight: CGFloat = 18
}

/// The columns in the track table, in display order.
/// Raw values are saved in `CollectionPreferences`, so don't rename existing cases.
enum TrackColumn: String, CaseIterable {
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
    var columns: [TrackColumn] = TrackColumn.allCases

    var body: some View {
        HStack(spacing: 1) {
            ForEach(columns, id: \.self) { column in
                Text(column.label)
                    .trackCell(column)
                    .background(BrowserTheme.headerBackground)
            }
        }
        .frame(height: BrowserTheme.headerHeight)
        .background(BrowserTheme.separator)
        .font(.system(size: 11))
        .foregroundStyle(BrowserTheme.secondaryText)
    }
}

struct TrackRow: View {
    let track: BrowserTrack
    var columns: [TrackColumn] = TrackColumn.allCases
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 1) {
            ForEach(columns, id: \.self) { column in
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
    // In a NavigationStack, as in the app, so the Edit button shows.
    NavigationStack {
        LibraryCollectionView()
    }
    .modelContainer(BrowserTrack.previewContainer())
}
