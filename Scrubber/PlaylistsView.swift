//// 
// Created for Scrubber on 12/17/26
// 

import SwiftData
import SwiftUI

/// Every playlist. Create with +, open one by tapping it, and swipe or long-press a playlist to
/// rename, duplicate or delete it.
struct PlaylistsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Playlist.createdAt) private var playlists: [Playlist]

    /// Shows the name prompt, for a new playlist or for `renamingPlaylist`.
    @State private var isNaming = false
    /// The playlist being renamed, or `nil` when creating a new one.
    @State private var renamingPlaylist: Playlist?
    @State private var nameDraft = ""
    /// The playlist that's open. Setting it pushes `PlaylistDetailView`.
    @State private var openPlaylist: Playlist?
    @State private var isExporting = false
    @State private var isImporting = false

    var body: some View {
        List {
            ForEach(playlists) { playlist in
                // A button plus `navigationDestination(item:)` rather than `NavigationLink(value:)`:
                // this screen is itself pushed by a view-based link in `TrackBrowser`, and a
                // type-based destination declared here gets registered twice, which resets the stack.
                Button {
                    openPlaylist = playlist
                } label: {
                    LabeledContent {
                        HStack {
                            Text("\(playlist.orderedEntries.count)")
                                .monospacedDigit()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    } label: {
                        Label(playlist.name, systemImage: "music.note.list")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing) {
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        modelContext.delete(playlist)
                    }
                }
                .swipeActions(edge: .leading) {
                    Button("Duplicate", systemImage: "plus.square.on.square") {
                        _ = playlist.duplicate(in: modelContext)
                    }
                    .tint(.blue)
                }
                .contextMenu {
                    Button("Rename", systemImage: "pencil") { startNaming(playlist) }
                    Button("Duplicate", systemImage: "plus.square.on.square") {
                        _ = playlist.duplicate(in: modelContext)
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        modelContext.delete(playlist)
                    }
                }
            }
        }
        .overlay {
            if playlists.isEmpty {
                ContentUnavailableView("No Playlists",
                                       systemImage: "music.note.list",
                                       description: Text("Tap + to create one, or import them from a rekordbox USB."))
            }
        }
        .navigationTitle("Playlists")
        .navigationDestination(item: $openPlaylist) { playlist in
            PlaylistDetailView(playlist: playlist)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Playlist", systemImage: "plus") { startNaming(nil) }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Export to USB", systemImage: "square.and.arrow.up") { isExporting = true }
                    .disabled(playlists.isEmpty)
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Import from USB", systemImage: "square.and.arrow.down") { isImporting = true }
            }
        }
        .sheet(isPresented: $isExporting) {
            ExportPlaylistsView()
        }
        .sheet(isPresented: $isImporting) {
            ImportFromUSBView()
        }
        .alert(renamingPlaylist == nil ? "New Playlist" : "Rename Playlist", isPresented: $isNaming) {
            TextField("Name", text: $nameDraft)
            Button("Cancel", role: .cancel) {}
            Button(renamingPlaylist == nil ? "Create" : "Save") { saveName() }
        }
    }

    private func startNaming(_ playlist: Playlist?) {
        renamingPlaylist = playlist
        nameDraft = playlist?.name ?? "New Playlist"
        isNaming = true
    }

    private func saveName() {
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "Untitled Playlist" : trimmed
        if let renamingPlaylist {
            renamingPlaylist.name = name
        } else {
            modelContext.insert(Playlist(name: name))
        }
    }
}

/// One playlist's tracks, in the Collection's dense table style. Add songs from the collection
/// with +, swipe left to remove one, and long-press and drag to reorder.
struct PlaylistDetailView: View {
    @Bindable var playlist: Playlist
    @Environment(\.modelContext) private var modelContext
    /// Uses the same column choices as the Collection.
    @Query private var preferences: [CollectionPreferences]
    @State private var isAddingSongs = false
    @State private var isExporting = false
    /// The selected slot (not track, since a track can appear more than once).
    @State private var selection: PersistentIdentifier?
    /// The track whose details are open. Setting it pushes `SongDetailView`.
    @State private var editingTrack: BrowserTrack?
    /// A track with no audio file, explained in an alert.
    @State private var unplayableTrack: BrowserTrack?
    @Environment(\.loadInWaveform) private var loadInWaveformAction

    private var columns: [TrackColumn] {
        preferences.first?.visibleColumns ?? TrackColumn.allCases
    }

    var body: some View {
        let entries = playlist.orderedEntries
        VStack(spacing: 0) {
            // Same info bar as the Collection, in place of a navigation title.
            Text("\(playlist.name) (\(entries.count) Tracks)")
                .font(.system(size: 11))
                .foregroundStyle(BrowserTheme.text)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .background(BrowserTheme.headerBackground)

            TrackHeaderRow(columns: columns)

            List {
                ForEach(entries) { entry in
                    if let track = entry.track {
                        TrackRow(track: track, columns: columns, isSelected: selection == entry.persistentModelID)
                            .contentShape(Rectangle())
                            // Select, showing the Load bar; tap again to deselect.
                            .onTapGesture {
                                selection = selection == entry.persistentModelID ? nil : entry.persistentModelID
                            }
                            .contextMenu {
                                Button("Load to Waveform", systemImage: "waveform") {
                                    selection = entry.persistentModelID
                                    loadInWaveform(track)
                                }
                                Button("Song Details", systemImage: "info.circle") {
                                    selection = entry.persistentModelID
                                    editingTrack = track
                                }
                            }
                            // A 1 pt black line under each row, edge to edge like the
                            // Collection's; the system separator is inset at the ends.
                            .padding(.bottom, 1)
                            .background(BrowserTheme.separator)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(BrowserTheme.rowBackground)
                            .listRowSeparator(.hidden)
                    }
                }
                .onDelete { offsets in
                    playlist.remove(atOffsets: offsets, in: modelContext)
                }
                .onMove { source, destination in
                    playlist.move(fromOffsets: source, toOffset: destination)
                }
            }
            .listStyle(.plain)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .environment(\.defaultMinListRowHeight, BrowserTheme.rowHeight)
            .scrollContentBackground(.hidden)
            .background(BrowserTheme.rowBackground)
            .overlay {
                if entries.isEmpty {
                    ContentUnavailableView {
                        Label("No Songs", systemImage: "music.note")
                    } description: {
                        Text("Add songs from your collection.")
                    } actions: {
                        Button("Add Songs") { isAddingSongs = true }
                    }
                }
            }

            if let selected = entries.first(where: { $0.persistentModelID == selection })?.track {
                SelectedTrackBar(track: selected) {
                    loadInWaveform(selected)
                } onDetails: {
                    editingTrack = selected
                }
            }
        }
        .background(BrowserTheme.separator)
        .navigationDestination(item: $editingTrack) { track in
            SongDetailView(track: track)
        }
        .noAudioFileAlert(for: $unplayableTrack)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Songs", systemImage: "plus") { isAddingSongs = true }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Export to USB", systemImage: "square.and.arrow.up") { isExporting = true }
                    .disabled(entries.isEmpty)
            }
            ToolbarItem(placement: .secondaryAction) {
                Toggle("Allow Duplicate Songs", isOn: $playlist.allowsDuplicates)
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Duplicate Playlist", systemImage: "plus.square.on.square") {
                    _ = playlist.duplicate(in: modelContext)
                }
            }
        }
        .sheet(isPresented: $isAddingSongs) {
            PlaylistTrackPicker(playlist: playlist)
        }
        .sheet(isPresented: $isExporting) {
            ExportPlaylistsView(preselected: playlist)
        }
    }

    /// Shows `track` in the waveform view, or explains why it can't.
    private func loadInWaveform(_ track: BrowserTrack) {
        if let request = track.waveformRequest {
            loadInWaveformAction(request)
        } else {
            unplayableTrack = track
        }
    }
}

/// Lists the whole collection; tap a track to add it to the end of `playlist`.
struct PlaylistTrackPicker: View {
    let playlist: Playlist
    @Environment(\.dismiss) private var dismiss
    @Query(sort: [SortDescriptor(\BrowserTrack.artist), SortDescriptor(\BrowserTrack.title)])
    private var tracks: [BrowserTrack]
    @State private var searchText = ""

    private var filteredTracks: [BrowserTrack] {
        guard !searchText.isEmpty else { return tracks }
        return tracks.filter {
            $0.title.localizedStandardContains(searchText) || $0.artist.localizedStandardContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            List(filteredTracks) { track in
                let count = playlist.entries.count { $0.track?.id == track.id }
                Button {
                    playlist.append(track)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(track.title)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        // How many times it's already in the playlist.
                        if count > 1 {
                            Text("×\(count)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        } else if count == 1 {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Already added and duplicates are off.
                .disabled(!playlist.canAdd(track))
            }
            .overlay {
                if tracks.isEmpty {
                    ContentUnavailableView("Collection Is Empty",
                                           systemImage: "music.note",
                                           description: Text("Add tracks to your collection from the waveform view first."))
                } else if filteredTracks.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .searchable(text: $searchText, prompt: "Title or artist")
            .navigationTitle("Add to \(playlist.name)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

#Preview("Playlists") {
    let container = BrowserTrack.previewContainer()
    let tracks = (try? container.mainContext.fetch(FetchDescriptor<BrowserTrack>())) ?? []
    let playlist = Playlist(name: "Warm Up")
    container.mainContext.insert(playlist)
    tracks.prefix(3).forEach { playlist.append($0) }
    return NavigationStack {
        PlaylistsView()
    }
    .modelContainer(container)
}

#Preview("Playlist") {
    let container = BrowserTrack.previewContainer()
    let tracks = (try? container.mainContext.fetch(FetchDescriptor<BrowserTrack>())) ?? []
    let playlist = Playlist(name: "Warm Up")
    container.mainContext.insert(playlist)
    tracks.prefix(4).forEach { playlist.append($0) }
    return NavigationStack {
        PlaylistDetailView(playlist: playlist)
    }
    .modelContainer(container)
}
