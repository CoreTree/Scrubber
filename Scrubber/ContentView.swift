import SwiftUI
import Playgrounds
import Charts

struct ContentView: View {
    private let screenWidth = UIScreen.current?.bounds.width
    var body: some View {
        VStack {
            WaveformView()
            Rectangle()
                .frame(width: screenWidth, height: 2, alignment: .center)
                .backgroundStyle(Color.gray)
            TrackBrowser()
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
