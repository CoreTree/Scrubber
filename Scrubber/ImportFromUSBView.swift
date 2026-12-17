////
// Created for Scrubber on 12/17/26
//

import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Choose a rekordbox USB, pick which of its playlists to bring over, and clone them (and
/// optionally every other song on it) into the collection.
struct ImportFromUSBView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @State private var root: URL?
    @State private var library: USBLibrary?
    @State private var isPickingDrive = false
    @State private var isLoading = false
    @State private var selection = Set<Int>()
    @State private var includeAllTracks = true
    @State private var progress: ExportProgress?
    @State private var result: USBImportResult?
    @State private var errorMessage: String?
    @State private var importTask: Task<Void, Never>?

    private var isImporting: Bool { importTask != nil }

    /// The songs that would be imported, each once.
    private var songCount: Int {
        guard let library else { return 0 }
        if includeAllTracks { return library.tracks.count }
        let ids = library.playlists.filter { selection.contains($0.id) }.flatMap(\.trackIDs)
        return Set(ids).count
    }

    private var byteCount: Int {
        guard let library else { return 0 }
        if includeAllTracks { return library.tracks.reduce(0) { $0 + $1.fileSize } }
        let ids = Set(library.playlists.filter { selection.contains($0.id) }.flatMap(\.trackIDs))
        return library.tracks.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.fileSize }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let library {
                        LabeledContent("Drive", value: library.deviceName.isEmpty ? (root?.lastPathComponent ?? "") : library.deviceName)
                        LabeledContent("Songs", value: "\(library.tracks.count)")
                    } else if isLoading {
                        HStack {
                            ProgressView()
                            Text("Reading the drive…")
                        }
                    } else {
                        Text("No drive chosen")
                            .foregroundStyle(.secondary)
                    }
                    Button("Choose USB Drive…", systemImage: "externaldrive") { isPickingDrive = true }
                        .accessibilityIdentifier("import.chooseDrive")
                } header: {
                    Text("rekordbox USB")
                } footer: {
                    Text("Choose the top of a drive exported from rekordbox or from Scrubber.")
                }

                if let library {
                    playlistSection(library)

                    Section {
                        Toggle("Include Songs Not in a Playlist", isOn: $includeAllTracks)
                    } footer: {
                        Text("\(songCount) songs, \(byteCount.formatted(.byteCount(style: .file))), will be copied into Scrubber. Songs already in your collection aren't copied again.")
                    }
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
            .disabled(isImporting)
            .navigationTitle("Import from USB")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isImporting ? "Stop" : "Done") {
                        if let importTask {
                            importTask.cancel()
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { startImport() }
                        .disabled(library == nil || songCount == 0 || isImporting)
                }
            }
            .fileImporter(isPresented: $isPickingDrive, allowedContentTypes: [.folder]) { picked in
                switch picked {
                case .success(let url): load(url)
                case .failure(let error): errorMessage = error.localizedDescription
                }
            }
            .interactiveDismissDisabled(isImporting)
        }
    }

    private func playlistSection(_ library: USBLibrary) -> some View {
        Section {
            if library.playlists.isEmpty {
                Text("This drive has no playlists.")
                    .foregroundStyle(.secondary)
            }
            ForEach(library.playlists, id: \.id) { playlist in
                let isSelected = selection.contains(playlist.id)
                Button {
                    if isSelected {
                        selection.remove(playlist.id)
                    } else {
                        selection.insert(playlist.id)
                    }
                } label: {
                    HStack {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        Text(playlist.name)
                        Spacer()
                        Text("\(playlist.trackIDs.count)")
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
                if !library.playlists.isEmpty {
                    Button(selection.count == library.playlists.count ? "Select None" : "Select All") {
                        selection = selection.count == library.playlists.count ? [] : Set(library.playlists.map(\.id))
                    }
                    .font(.caption)
                    .textCase(nil)
                }
            }
        } footer: {
            Text("Playlists with the same name as one you have get the missing songs added.")
        }
    }

    private func resultSection(_ result: USBImportResult) -> some View {
        Section("Result") {
            Label("Added \(result.addedTracks) songs and \(result.createdPlaylists) playlists.",
                  systemImage: "checkmark.circle")
            if result.relinkedTracks > 0 {
                Label("Linked \(result.relinkedTracks) songs that had no file.", systemImage: "link")
            }
            if result.existingTracks > 0 {
                Label("\(result.existingTracks) songs were already in your collection.", systemImage: "info.circle")
            }
            if result.updatedPlaylists > 0 {
                Label("Added songs to \(result.updatedPlaylists) existing playlists.", systemImage: "music.note.list")
            }
            if !result.skipped.isEmpty {
                DisclosureGroup("Skipped \(result.skipped.count) songs") {
                    ForEach(result.skipped, id: \.self) { Text($0).font(.caption) }
                }
            }
        }
    }

    // MARK: - Actions

    private func load(_ url: URL) {
        root = url
        library = nil
        result = nil
        errorMessage = nil
        isLoading = true
        Task {
            do {
                let loaded = try await Self.readLibrary(at: url)
                library = loaded
                selection = Set(loaded.playlists.map(\.id))
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    /// Decrypting takes a moment (256,000 key-derivation rounds), so it's done off the main actor.
    @concurrent
    nonisolated private static func readLibrary(at root: URL) async throws -> USBLibrary {
        let isScoped = root.startAccessingSecurityScopedResource()
        defer { if isScoped { root.stopAccessingSecurityScopedResource() } }
        return try OneLibraryReader.read(driveAt: root)
    }

    private func startImport() {
        guard let library, let root else { return }
        result = nil
        errorMessage = nil
        progress = ExportProgress(fraction: 0, message: "Starting")
        let playlistIDs = selection
        let includeAll = includeAllTracks
        importTask = Task {
            do {
                result = try await USBImporter.importLibrary(library, playlistIDs: playlistIDs, includeAllTracks: includeAll,
                                                             from: root, into: modelContext) { update in
                    progress = update
                }
            } catch is CancellationError {
                errorMessage = "Import stopped. Nothing was added to the collection; copied files are reused next time."
            } catch {
                errorMessage = error.localizedDescription
            }
            progress = nil
            importTask = nil
        }
    }
}

#Preview {
    ImportFromUSBView()
        .modelContainer(BrowserTrack.previewContainer())
}
