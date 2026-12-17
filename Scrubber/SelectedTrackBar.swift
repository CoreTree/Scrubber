////
// Created for Scrubber on 12/17/26
//

import SwiftUI

/// Shown under a track list while a track is selected: what's selected, plus buttons to load
/// it into the waveform view or open its details. Used by the Collection and playlists.
struct SelectedTrackBar: View {
    let track: BrowserTrack
    let onLoad: () -> Void
    let onDetails: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.subheadline.weight(.semibold))
                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(BrowserTheme.secondaryText)
            }
            .lineLimit(1)
            .foregroundStyle(BrowserTheme.text)
            Spacer()
            Button("Details", systemImage: "info.circle", action: onDetails)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("selectedTrack.details")
            Button("Load", systemImage: "waveform", action: onLoad)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("selectedTrack.load")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(BrowserTheme.headerBackground)
    }
}

extension BrowserTrack {
    /// A request to show this track in the waveform view, or `nil` if its audio file can't be
    /// found.
    var waveformRequest: WaveformLoadRequest? {
        guard let sourceBookmark, SourceFileStatus.check(sourceBookmark) == .available else { return nil }
        return WaveformLoadRequest(bookmark: sourceBookmark, title: title, artist: artist, album: album, genre: genre)
    }
}

extension View {
    /// Explains that `track` can't be loaded because its audio file isn't known.
    func noAudioFileAlert(for track: Binding<BrowserTrack?>) -> some View {
        alert("No Audio File",
              isPresented: Binding(get: { track.wrappedValue != nil }, set: { if !$0 { track.wrappedValue = nil } }),
              presenting: track.wrappedValue) { _ in
            Button("OK", role: .cancel) {}
        } message: { track in
            Text("Scrubber doesn't know where the audio file for \(track.title) is. Open it with the folder button above the waveform, then it'll load from here next time.")
        }
    }
}
