//
// Created for Scrubber on 12/11/26
// 

import Foundation

enum BrowserViewState: String, Hashable {
    case Collection
    case Playlists
    case RelatedTrackList
    case TrackSuggestions
    case iTunes
    case AppleMusic
    case Spotify
    case Beatport
    case Tidal
    case LocalComputer
    case ExternalDrives
    
    static func all() -> [String:BrowserViewState] {
        let result:[String:BrowserViewState] = [
            "Collection": .Collection,
            "Playlists": .Playlists,
            "Track Suggestions": .TrackSuggestions,
            "iTunes": .iTunes,
            "Apple Music": .AppleMusic,
            "Spotify": .Spotify,
            "Beatport": .Beatport,
            "Tidal": .Tidal,
            "Local Computer": .LocalComputer,
            "External Drives": .ExternalDrives
        ]
//        for volumeName in TrackBrowser.fetchRemovableVolumeNames() {
//            result[volumeName] = .USB(volumeName: volumeName)
//        }
        return result
    }
}
