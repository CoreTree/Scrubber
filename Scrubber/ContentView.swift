import SwiftUI
import Playgrounds
import Charts

struct ContentView: View {
    /// Share of the screen height the waveform takes up in portrait.
    private static let waveformPortraitFraction: CGFloat = 0.3
    
    private let screenWidth = UIScreen.current?.bounds.width
    var body: some View {
        GeometryReader { geometry in
            let isPortrait = geometry.size.height > geometry.size.width
            VStack {
                WaveformView()
                    // In landscape, leave the waveform's height flexible as before.
                    .frame(height: isPortrait ? geometry.size.height * Self.waveformPortraitFraction : nil)
                Rectangle()
                    .frame(width: screenWidth, height: 2, alignment: .center)
                    .backgroundStyle(Color.gray)
                TrackBrowser()
            }
        }
    }
}

#Preview {
    ContentView()
}

#Playground {
//    let usb_A = BrowserViewState.USB(volumeName: "A")
    print(TrackBrowser.fetchRemovableVolumeNames())
}
