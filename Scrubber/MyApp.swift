import SwiftData
import SwiftUI

@main struct MyApp: App {
    /// Set only when the UI tests ask for a prepared store.
    private let testContainer = UITestSupport.container()

    var body: some Scene {
        WindowGroup {
            if let testContainer {
                content.modelContainer(testContainer)
            } else {
                content.modelContainer(for: [BrowserTrack.self, CollectionPreferences.self, Playlist.self, PlaylistEntry.self])
            }
        }
    }

    private var content: some View {
        ContentView()
        #if os(macos)
            .frame(minWidth: 800, minHeight: 600)
        #endif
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
