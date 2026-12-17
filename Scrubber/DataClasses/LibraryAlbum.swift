//// 
// Created for Scrubber on 12/14/26
// 

import SwiftData
import Foundation

@Model
class LibraryAlbum {
    var id:UUID = UUID()
    var name:String
    var artist:String
    var composer:String
    var bpm:Int
    var chord:MusicChords
    
    init(name:String, artist:String, composer:String, bpm:Int, chord:MusicChords=MusicChords(chord: .F, isSharp: true)) {
        self.name = name
        self.artist = artist
        self.composer = composer
        self.bpm = bpm
        self.chord = chord
    }
}
