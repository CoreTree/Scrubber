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
    
    private let screenWidth = UIScreen.current?.bounds.width
    var body: some View {
        GeometryReader { geometry in
            let isPortrait = geometry.size.height > geometry.size.width
            VStack {
                WaveformView(loadedTrack: $loadedTrack)
                    // In landscape, leave the waveform's height flexible as before.
                    .frame(height: isPortrait ? geometry.size.height * Self.waveformPortraitFraction : nil)
                
                Button(isLoadedTrackInLibrary ? "In Library" : "Add To Library",
                       systemImage: isLoadedTrackInLibrary ? "checkmark" : "plus") {
                    addLoadedTrackToLibrary()
                }
                .buttonStyle(.bordered)
                .disabled(loadedTrack == nil || isLoadedTrackInLibrary)
                
                Rectangle()
                    .frame(width: screenWidth, height: 2, alignment: .center)
                    .backgroundStyle(Color.gray)
                TrackBrowser()
            }
        }
    }
    
    /// Whether a track with the same title and artist as the loaded one is already in the collection.
    private var isLoadedTrackInLibrary: Bool {
        guard let loadedTrack else { return false }
        return libraryTracks.contains { $0.title == loadedTrack.title && $0.artist == loadedTrack.artist }
    }
    
    /// Saves the loaded track to the collection. BPM and key aren't detected yet, so they're left empty.
    private func addLoadedTrackToLibrary() {
        guard let loadedTrack, !isLoadedTrackInLibrary else { return }
        modelContext.insert(BrowserTrack(
            title: loadedTrack.title,
            artist: loadedTrack.artist,
            album: loadedTrack.album,
            genre: loadedTrack.genre,
            bpm: 0,
            duration: loadedTrack.duration
        ))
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
