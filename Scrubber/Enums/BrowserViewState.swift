//
// Created for Scrubber on 12/11/26
// 

import Foundation

enum BrowserViewState {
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
    case USB(volumeName:String)
    
    static func all() -> [String:BrowserViewState] {
        var result:[String:BrowserViewState] = [
            "Collection": .Collection,
            "Playlists": .Playlists,
            "Track Suggestions": .TrackSuggestions,
            "iTunes": .iTunes,
            "Apple Music": .AppleMusic,
            "Spotify": .Spotify,
            "Beatport": .Beatport,
            "Tidal": .Tidal,
            "Local Computer": .LocalComputer
        ]
        for volumeName in TrackBrowser.fetchRemovableVolumeNames() {
            result[volumeName] = .USB(volumeName: volumeName)
        }
        return result
    }
}
