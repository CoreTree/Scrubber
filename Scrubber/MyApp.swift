import SwiftData
import SwiftUI

@main struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
            #if os(macos)
                .frame(minWidth: 800, minHeight: 600)
            #endif
        }
        .modelContainer(for: [BrowserTrack.self, CollectionPreferences.self, Playlist.self, PlaylistEntry.self])
    }
}

extension UIWindow {
    static var current: UIWindow? {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if window.isKeyWindow { return window }
            }
        }
        return nil
    }
}

extension UIScreen {
    static var current: UIScreen? {
        UIWindow.current?.screen
    }
}

extension String {
    subscript(intRange:Range<Int>) -> String {
        let start = index(startIndex, offsetBy: intRange.lowerBound)
        let end = index(startIndex, offsetBy: min(count, intRange.upperBound))
        return String(self[start..<end])
    }
}
