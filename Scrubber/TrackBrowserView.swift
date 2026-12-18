//
// Created for Scrubber on 12/11/26
// 

import Playgrounds
import SwiftData
import SwiftUI

struct TrackBrowser: View {
    private let currentView: BrowserViewState? = nil
    private let allStates = BrowserViewState.all()
    
    var body: some View {
        NavigationStack {
            List(allStates.keys.sorted(), id: \.self) { stateKey in
                NavigationLink(stateKey[2..<stateKey.count], destination: {
                    destination(for: stateKey)
                })
            }
        }
    }
    
    /// The view pushed onto the stack for each browser entry.
    @ViewBuilder
    private func destination(for stateKey: String) -> some View {
        switch allStates[stateKey] {
        case .Collection:
            LibraryCollectionView()
        case .Playlists:
            PlaylistsView()
        #if os(macos)
        case .LocalComputer:
            FolderView(directory: "/")
        case .HomeDirectory:
            FolderView(directory: URL.homeDirectory.pathComponents[1..<3].joined(separator: "/"))
        case .ExternalDrives:
            FolderView(directory: "/Volumes/")
        #elseif os(ios)
        case .ExternalDrives:
            FolderView(directory: FileManager()
                                    .mountedVolumeURLs(includingResourceValuesForKeys: [
                                            .isReadableKey,
                                            .isWritableKey
                                        ], options: .skipHiddenVolumes)![0].absoluteString)
        #endif
        default:
            Text(stateKey[2..<stateKey.count])
        }
    }
    
    static func fetchRemovableVolumeNames() -> [String] {
        let fileManager = FileManager()
        let keys = [URLResourceKey.volumeNameKey, URLResourceKey.volumeIsRemovableKey]
        let paths = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes)
        if let urls = paths as? [NSURL] {
            var result = urls.map { $0.lastPathComponent ?? "" }
            if result.first == "/" {
                let _ = result.dropFirst()
            }
            return result
        }
        return []
    }
}

#Preview {
    TrackBrowser()
        .modelContainer(BrowserTrack.previewContainer())
}

#Playground {
    print("/\(URL.homeDirectory.pathComponents[1..<3].joined(separator: "/")[0..<12])/")
}
