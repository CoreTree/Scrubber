//// 
// Created for Scrubber on 12/13/26
// 

import SwiftUI

class FolderViewGlobalVar {
    static var lookup:[String:String] = [:]
}

struct FolderView: View {
    let directory:String
    private let fileManager = FileManager()
    
    var body: some View {
        NavigationStack {
            List(buildDirectoryList(directory: directory), id: \.self) { item in
                HStack {
                    Image(systemName: FolderViewGlobalVar.lookup[item]! == "directory" ? "folder" : "document")
                    NavigationLink(item, destination: {
                        if FolderViewGlobalVar.lookup[item]! == "directory" {
                            FolderView(directory: "\(directory)/\(item)")
                        } else {
                            Text("\(item)")
                        }
                    })
                }
            }
        }
    }
    
    func listDirectory(directory:String) -> [String:[String]] {
        do {
            var contents = try fileManager.contentsOfDirectory(at: URL(filePath: directory), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            contents.removeAll(where: { i in
                ["Macintosh HD", "Recovery", "com.apple.TimeMachine.localsnapshots"].map { $0.lowercased() }.contains(i.lastPathComponent.lowercased()) || i.lastPathComponent.starts(with: ".")
            })
            var directoryOrFile:[String:[String]] = ["file":[],"directory":[]]
            var isDir:ObjCBool = false
            for content in contents {
                if fileManager.fileExists(atPath: "\(directory)/\(content)", isDirectory: &isDir) && !isDir.boolValue {
                    directoryOrFile["file"]!.append(content.lastPathComponent)
                } else {
                    directoryOrFile["directory"]!.append(content.lastPathComponent)
                }
            }
            return directoryOrFile
        } catch {
        }
        return [:]
    }
    
    func buildDirectoryList(directory:String) -> [String] {
        let paths = listDirectory(directory: directory)
        var result:[String] = []
        result += (paths["directory"] ?? []).sorted()
        let _ = (paths["directory"] ?? []).map { FolderViewGlobalVar.lookup["\($0)"] = "directory"}
        result += (paths["file"] ?? []).sorted()
        let _ = (paths["file"] ?? []).map { FolderViewGlobalVar.lookup["\($0)"] = "file" }
        return result
    }
}

#Preview {
    FolderView(directory: FileManager().mountedVolumeURLs(includingResourceValuesForKeys: [.isReadableKey, .isWritableKey])![0].relativeString)
}
