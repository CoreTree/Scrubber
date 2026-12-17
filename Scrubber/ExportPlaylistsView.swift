////
// Created for Scrubber on 12/17/26
//

import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Choose playlists and a folder, then export them to a rekordbox USB layout. Each song is
/// copied from wherever it was added from; songs whose file can't be found are listed first,
/// with a way to locate them.
struct ExportPlaylistsView: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Playlist.createdAt) private var playlists: [Playlist]

    @State private var selection: Set<PersistentIdentifier>
    @State private var destination: URL? = Self.defaultDestination
    /// The name the players show for the USB. Blank uses `suggestedDeviceName`.
    @AppStorage("exportDeviceName") private var deviceName = ""
    /// The destination drive's label (or folder name), shown as the name field's placeholder.
    @State private var suggestedDeviceName = ""
    /// Songs in the selected playlists whose audio file can't be found right now.
    @State private var unavailable: [(track: BrowserTrack, status: SourceFileStatus)] = []
    /// Whether the file picker is showing.
    @State private var isPicking = false
    /// What the file picker is choosing. Kept apart from `isPicking` because the picker clears
    /// its presentation binding before calling the completion handler.
    @State private var pickerPurpose: PickerPurpose = .destination
    @State private var progress: ExportProgress?
    @State private var result: ExportResult?
    @State private var errorMessage: String?
    @State private var exportTask: Task<Void, Never>?

    /// - Parameter preselected: A playlist to tick when the sheet opens, e.g. the one being viewed.
    init(preselected: Playlist? = nil) {
        _selection = State(initialValue: preselected.map { [$0.persistentModelID] } ?? [])
    }

    private enum PickerPurpose {
        case destination
        case source(BrowserTrack)
    }

    /// On the Mac, exports go to a fixed test folder (a different folder can still be chosen).
    /// On iPhone and iPad a folder must be chosen.
    private static var defaultDestination: URL? {
        ProcessInfo.processInfo.isiOSAppOnMac
            ? URL(filePath: "/Users/lynx/Desktop/temp_exporttests/", directoryHint: .isDirectory)
            : nil
    }

    private var isExporting: Bool { exportTask != nil }

    private var selectedPlaylists: [Playlist] {
        playlists.filter { selection.contains($0.persistentModelID) }
    }

    /// Each song in the selected playlists once, in playlist order.
    private var selectedTracks: [BrowserTrack] {
        var seen = Set<UUID>()
        return selectedPlaylists.flatMap { $0.orderedEntries.compactMap(\.track) }.filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        NavigationStack {
            Form {
                playlistSection

                Section("Destination") {
                    Text(destination?.path(percentEncoded: false) ?? "No folder chosen")
                        .foregroundStyle(destination == nil ? .secondary : .primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("export.destination")
                    Button("Choose Folder…", systemImage: "folder") { pick(.destination) }
                        .accessibilityIdentifier("export.chooseFolder")
                }

                Section {
                    TextField("USB Name", text: $deviceName,
                              prompt: Text(suggestedDeviceName.isEmpty ? "USB Name" : suggestedDeviceName))
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("export.deviceName")
                } header: {
                    Text("USB Name")
                } footer: {
                    Text("Shown on the players. Leave blank to use the drive's name.")
                }

                if !unavailable.isEmpty {
                    unavailableSection
                }

                if let progress {
                    Section("Progress") {
                        ProgressView(value: progress.fraction)
                        Text(progress.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                if let result {
                    resultSection(result)
                }
            }
            .disabled(isExporting)
            .navigationTitle("Export to USB")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isExporting ? "Stop" : "Done") {
                        if let exportTask {
                            exportTask.cancel()
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export") { startExport() }
                        .disabled(selection.isEmpty || destination == nil || isExporting
                                  || unavailable.count == selectedTracks.count)
                }
            }
            // One picker for both the destination folder and locating songs; two `fileImporter`s
            // on the same view would conflict.
            .fileImporter(isPresented: $isPicking, allowedContentTypes: pickerTypes) { picked in
                handlePick(picked)
            }
            .interactiveDismissDisabled(isExporting)
            // Re-check the songs' files whenever the selection changes.
            .task(id: selection) { checkSources() }
            .task(id: destination) {
                suggestedDeviceName = destination.map(RekordboxExporter.suggestedDeviceName(for:)) ?? ""
            }
        }
    }

    // MARK: - Sections

    private var playlistSection: some View {
        Section {
            ForEach(playlists) { playlist in
                let isSelected = selection.contains(playlist.persistentModelID)
                Button {
                    if isSelected {
                        selection.remove(playlist.persistentModelID)
                    } else {
                        selection.insert(playlist.persistentModelID)
                    }
                } label: {
                    HStack {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        Text(playlist.name)
                        Spacer()
                        Text("\(playlist.orderedEntries.count)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text("Playlists")
                Spacer()
                Button(selection.count == playlists.count ? "Select None" : "Select All") {
                    selection = selection.count == playlists.count
                        ? []
                        : Set(playlists.map(\.persistentModelID))
                }
                .font(.caption)
                .textCase(nil)
            }
        } footer: {
            if !selection.isEmpty {
                Text("\(selectedTracks.count) songs will be copied from where they were added from.")
            }
        }
    }

    private var unavailableSection: some View {
        Section {
            ForEach(unavailable, id: \.track.id) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.track.title)
                        Text(item.status == .notLinked ? "Added before files were remembered" : "File not found")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Locate…") { pick(.source(item.track)) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("export.locate.\(item.track.title)")
                }
            }
        } header: {
            Text("Songs Without a File")
        } footer: {
            Text("These will be skipped unless you locate their audio files.")
        }
    }

    private func resultSection(_ result: ExportResult) -> some View {
        Section("Result") {
            Label("Exported \(result.exportedTracks) songs in \(result.playlists) playlists.",
                  systemImage: "checkmark.circle")
            ForEach(result.warnings, id: \.self) { warning in
                Label(warning, systemImage: "info.circle")
                    .foregroundStyle(.orange)
            }
            if !result.skipped.isEmpty {
                DisclosureGroup("Skipped \(result.skipped.count) songs") {
                    ForEach(result.skipped, id: \.self) { Text($0).font(.caption) }
                }
            }
        }
    }

    // MARK: - Source files

    private var pickerTypes: [UTType] {
        switch pickerPurpose {
        case .destination: [.folder]
        case .source: [.audio]
        }
    }

    private func pick(_ purpose: PickerPurpose) {
        pickerPurpose = purpose
        isPicking = true
    }

    private func checkSources() {
        unavailable = selectedTracks.compactMap { track in
            let status = SourceFileStatus.check(track.sourceBookmark)
            return status == .available ? nil : (track, status)
        }
    }

    private func handlePick(_ picked: Result<URL, Error>) {
        switch picked {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let url):
            switch pickerPurpose {
            case .destination:
                destination = url
            case .source(let track):
                // Bookmark while access is held, so it keeps permission to read the file later.
                let isScoped = url.startAccessingSecurityScopedResource()
                defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    track.sourceBookmark = try url.bookmarkData()
                    checkSources()
                } catch {
                    errorMessage = "Couldn't link \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Exporting

    private func startExport() {
        guard let destination else { return }
        // Copy what's needed out of SwiftData, in the playlists' list order.
        let tracks = selectedTracks.map { track in
            ExportTrack(id: track.id, title: track.title, artist: track.artist, album: track.album,
                        genre: track.genre, bpm: track.bpm, duration: track.duration, key: track.key,
                        sourceBookmark: track.sourceBookmark)
        }
        let chosen = selectedPlaylists.map { playlist in
            ExportPlaylist(name: playlist.name, trackIDs: playlist.orderedEntries.compactMap { $0.track?.id })
        }
        let tracksByID = Dictionary(selectedTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        result = nil
        errorMessage = nil
        progress = ExportProgress(fraction: 0, message: "Starting")
        exportTask = Task {
            do {
                let finished = try await RekordboxExporter.export(playlists: chosen, tracks: tracks, to: destination,
                                                                  deviceName: deviceName) { update in
                    progress = update
                }
                // Keep links to files that moved working next time.
                for (id, bookmark) in finished.refreshedBookmarks {
                    tracksByID[id]?.sourceBookmark = bookmark
                }
                result = finished
            } catch is CancellationError {
                errorMessage = "Export stopped. The folder may be incomplete."
            } catch {
                errorMessage = error.localizedDescription
            }
            progress = nil
            exportTask = nil
        }
    }
}

#Preview {
    let container = BrowserTrack.previewContainer()
    let tracks = (try? container.mainContext.fetch(FetchDescriptor<BrowserTrack>())) ?? []
    let playlist = Playlist(name: "Warm Up")
    container.mainContext.insert(playlist)
    tracks.prefix(3).forEach { playlist.append($0) }
    return ExportPlaylistsView(preselected: playlist)
        .modelContainer(container)
}
