//// 
// Created for Scrubber on 12/11/26
// 

import SwiftUI

struct TrackBrowser:View {
    private let currentView: BrowserViewState? = nil
    private let allStates = BrowserViewState.all()
    
    var body: some View {
        NavigationStack {
            List(allStates.keys.map { String($0) }, id: \.self) { stateKey in
                NavigationLink(stateKey, value: stateKey)
            }
            .navigationDestination(for: BrowserViewState.self) { stateKey in
                Text(stateKey)
            }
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
}
