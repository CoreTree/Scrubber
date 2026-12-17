import SwiftUI
import SwiftData
import Playgrounds
import Charts

struct ContentView: View {
    /// Share of the screen height the waveform takes up in portrait.
    private static let waveformPortraitFraction: CGFloat = 0.3
    
    @Environment(\.modelContext) private var modelContext
    /// Everything in the collection, used to tell whether the loaded track is already in it.
    @Query private var libraryTracks: [BrowserTrack]
    /// The track currently shown in the waveform view.
    @State private var loadedTrack: TrackMetadata?
    /// The collection track most recently tapped, for the waveform view to load.
    @State private var waveformRequest: WaveformLoadRequest?

    private let screenWidth = UIScreen.current?.bounds.width
    var body: some View {
        GeometryReader { geometry in
            let isPortrait = geometry.size.height > geometry.size.width
            VStack {
                WaveformView(loadedTrack: $loadedTrack, request: waveformRequest)
                    // In landscape, leave the waveform's height flexible as before.
                    .frame(height: isPortrait ? geometry.size.height * Self.waveformPortraitFraction : nil)
                
                HStack {
                    // Detected key, Camelot code first since that's what DJs mix by. Kept short
                    // (e.g. "7A · Dm") so the row fits on a phone; Song Details shows "D minor".
                    Label {
                        if let key = loadedTrack?.key {
                            Text("\(key.camelot) · \(key.shortName)")
                        } else {
                            Text("Key: —")
                        }
                    } icon: {
                        Image(systemName: "music.note")
                    }
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)

                    // Detected tempo, e.g. "140 BPM" or "92.5 BPM".
                    Label {
                        if let bpm = loadedTrack?.bpm {
                            Text("\(bpm.formatted(.number.precision(.fractionLength(0...1)))) BPM")
                        } else {
                            Text("BPM: —")
                        }
                    } icon: {
                        Image(systemName: "metronome")
                    }
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)

                    Spacer()

                    Button(isLoadedTrackInLibrary ? "In Library" : "Add To Library",
                           systemImage: isLoadedTrackInLibrary ? "checkmark" : "plus") {
                        addLoadedTrackToLibrary()
                    }
                    .buttonStyle(.bordered)
                    .disabled(loadedTrack == nil || isLoadedTrackInLibrary)
                }
                .padding(.horizontal)

                Rectangle()
                    .frame(width: screenWidth, height: 2, alignment: .center)
                    .backgroundStyle(Color.gray)
                TrackBrowser()
                    .environment(\.loadInWaveform, { waveformRequest = $0 })
            }
        }
        .onChange(of: loadedTrack) { relinkLoadedTrack() }
    }

    /// When a track already in the collection is loaded, remember where its audio file is, so
    /// tracks added before bookmarks were saved (or whose file moved) can be exported.
    private func relinkLoadedTrack() {
        guard let loadedTrack, let bookmark = loadedTrack.sourceBookmark else { return }
        for track in libraryTracks
        where track.title == loadedTrack.title && track.artist == loadedTrack.artist && track.sourceBookmark != bookmark {
            track.sourceBookmark = bookmark
        }
    }
    
    /// Whether a track with the same title and artist as the loaded one is already in the collection.
    private var isLoadedTrackInLibrary: Bool {
        guard let loadedTrack else { return false }
        return libraryTracks.contains { $0.title == loadedTrack.title && $0.artist == loadedTrack.artist }
    }
    
    /// Saves the loaded track to the collection, with its detected key (as a Camelot code) and BPM.
    /// Either is left empty if it couldn't be detected.
    private func addLoadedTrackToLibrary() {
        guard let loadedTrack, !isLoadedTrackInLibrary else { return }
        let track = BrowserTrack(
            title: loadedTrack.title,
            artist: loadedTrack.artist,
            album: loadedTrack.album,
            genre: loadedTrack.genre,
            bpm: loadedTrack.bpm ?? 0,
            duration: loadedTrack.duration,
            key: loadedTrack.key?.camelot ?? ""
        )
        track.sourceBookmark = loadedTrack.sourceBookmark
        modelContext.insert(track)
    }
}

#Preview {
    ContentView()
        .modelContainer(BrowserTrack.previewContainer())
}

#Playground {
//    let usb_A = BrowserViewState.USB(volumeName: "A")
    print(TrackBrowser.fetchRemovableVolumeNames())
}
