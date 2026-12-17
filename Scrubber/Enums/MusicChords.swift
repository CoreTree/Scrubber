//// 
// Created for Scrubber on 12/14/26
// 

import Foundation

enum Chord: String, Codable {
    case A
    case B
    case C
    case D
    case E
    case F
    case G
}

struct MusicChords: Codable {
    var chord:Chord
    var isMajor:Bool
    var isMinor:Bool
    var isSharp:Bool
    var isFlat:Bool
    var nthChord:Int
    var flatChord:Int
    
    init(chord:Chord, isMajor:Bool = false, isMinor:Bool = false, isSharp:Bool = false, isFlat:Bool = false, nthChord:Int = 0, flatChord:Int = 0) {
        self.chord = chord
        self.isMajor = isMajor
        self.isMinor = isMinor
        self.isSharp = isSharp
        self.isFlat = isFlat
        self.nthChord = nthChord
        self.flatChord = flatChord
    }
}
