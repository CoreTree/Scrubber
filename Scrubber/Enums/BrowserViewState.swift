//
// Created for Scrubber on 12/11/26
// 

import Foundation

enum BrowserViewState: String, Hashable {
    case Collection = "01Collection"
    case Playlists = "02Playlists"
    case RelatedTrackList = "03Related Track List"
    case TrackSuggestions = "04Track Suggestions"
    case iTunes = "05iTunes"
    case AppleMusic = "06Apple Music"
    case Spotify = "07Spotify"
    case Beatport = "08Beatport"
    case Tidal = "09Tidal"
    case LocalComputer = "10Local Computer"
    case HomeDirectory = "11Home Directory"
    case ExternalDrives = "12External Drives"
    
    static func all() -> [String:BrowserViewState] {
        let result:[String:BrowserViewState] = [
            BrowserViewState.Collection.rawValue:       .Collection,
            BrowserViewState.Playlists.rawValue:        .Playlists,
            BrowserViewState.TrackSuggestions.rawValue: .TrackSuggestions,
            BrowserViewState.iTunes.rawValue:           .iTunes,
            BrowserViewState.AppleMusic.rawValue:       .AppleMusic,
            BrowserViewState.Spotify.rawValue:          .Spotify,
            BrowserViewState.Beatport.rawValue:         .Beatport,
            BrowserViewState.Tidal.rawValue:            .Tidal,
            BrowserViewState.LocalComputer.rawValue:    .LocalComputer,
            BrowserViewState.HomeDirectory.rawValue:    .HomeDirectory,
            BrowserViewState.ExternalDrives.rawValue:   .ExternalDrives
        ]
        return result
    }
}
