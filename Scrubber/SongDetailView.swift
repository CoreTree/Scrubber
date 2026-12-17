//// 
// Created for Scrubber on 12/16/26
// 

import SwiftData
import SwiftUI

/// Shows and edits one track in the collection. Changes are written straight to the SwiftData
/// model, so they're saved automatically and show up in the Collection table.
struct SongDetailView: View {
    @Bindable var track: BrowserTrack
    
    var body: some View {
        Form {
            Section("Track") {
                LabeledContent("Title") {
                    TextField("Title", text: $track.title)
                }
                LabeledContent("Artist") {
                    TextField("Artist", text: $track.artist)
                }
                LabeledContent("Album") {
                    TextField("Album", text: $track.album)
                }
                LabeledContent("Genre") {
                    TextField("Genre", text: $track.genre)
                }
            }
            
            Section("Mixing") {
                LabeledContent("BPM") {
                    TextField("BPM", value: $track.bpm, format: .number.precision(.fractionLength(0...2)))
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                }
                LabeledContent("Key") {
                    TextField("e.g. 8A", text: $track.key)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                }
                // Follows the Camelot code above, so editing it updates this too.
                LabeledContent("Musical Key", value: MusicalKey(camelot: track.key)?.name ?? "—")
                // The length comes from the audio file, so it isn't editable.
                LabeledContent("Time", value: Self.timeString(track.duration))
            }
        }
        .multilineTextAlignment(.trailing)
        .navigationTitle(track.title.isEmpty ? "Untitled" : track.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
    
    private static func timeString(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

#Preview {
    let container = BrowserTrack.previewContainer()
    let track = (try? container.mainContext.fetch(FetchDescriptor<BrowserTrack>()))?.first
        ?? BrowserTrack(title: "Sample Track", artist: "Sample Artist", bpm: 128, duration: 200)
    return NavigationStack {
        SongDetailView(track: track)
    }
    .modelContainer(container)
}
