//// 
// Created for Scrubber on 12/14/26
// 

import SwiftData

@Model
class LibrarySong {
    var name:String
    var albumId:String
    
    init(name:String, albumId:String) {
        self.name = name
        self.albumId = albumId
    }
}
