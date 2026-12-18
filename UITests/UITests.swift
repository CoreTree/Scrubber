////
// Created for Scrubber on 12/15/26
//
// Export sheet: songs added before files were remembered can be located without touching the
// export destination, and the destination and Locate… pickers stay independent. Track lists:
// tapping a song shows the Load bar.

import Testing
import XCUIAutomation

/// The export sheet's pickers and the Load bar under track lists.
///
/// Serialized, and kept in one suite: every test drives the same app on the same device, and
/// Swift Testing would otherwise run them in parallel, relaunching the app under each other.
///
/// Each test launches the app itself and quits it with `defer` before returning. Quitting from
/// `deinit` doesn't work: the instance can be released after the next test has launched, and
/// its `terminate()` then kills that test's app.
@MainActor
@Suite("App UI", .serialized)
struct ExportSheetUITests {
    /// Must match `UITestSupport` in the app.
    static let playlistName = "UI Test Playlist"
    static let songTitles = ["Bird Phone", "Night Shift"]

    let app = XCUIApplication()

    /// Launches the app with the test collection and waits until it's ready.
    private func launch() throws {
        app.launchArguments = ["-UITestUnlinkedSongs"]
        app.launch()
        try #require(app.wait(for: .runningForeground, timeout: 10), "app didn't come to the foreground")
    }

    /// Goes Playlists → the test playlist.
    private func openPlaylist() throws {
        if app.state != .runningForeground {
            try launch()
        }
        let playlists = app.buttons["Playlists"].firstMatch
        try #require(playlists.waitForExistence(timeout: 5))
        playlists.tap()

        let playlist = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", Self.playlistName)).firstMatch
        try #require(playlist.waitForExistence(timeout: 5))
        playlist.tap()
    }

    /// Goes Playlists → the test playlist → Export to USB, so the playlist is preselected.
    private func openExportSheet() throws {
        try openPlaylist()

        let export = app.buttons["Export to USB"].firstMatch
        try #require(export.waitForExistence(timeout: 5))
        export.tap()

        try #require(app.navigationBars["Export to USB"].waitForExistence(timeout: 5))
    }

    private var destination: XCUIElement { app.staticTexts["export.destination"] }

    private func locateButton(_ title: String) -> XCUIElement {
        app.buttons["export.locate.\(title)"]
    }

    /// Taps `element` once it can be tapped. The export sheet redraws just after opening (it
    /// re-checks the songs' files and the drive name), and a tap on a row that's being replaced
    /// is lost.
    private func tapWhenReady(_ element: XCUIElement) throws {
        try #require(element.waitForExistence(timeout: 5), "\(element) doesn't exist")
        try #require(element.wait(for: \.isHittable, toEqual: true, timeout: 5), "\(element) isn't tappable")
        element.tap()
    }

    /// Waits for the system file picker and closes it without choosing anything.
    private func cancelFilePicker() throws {
        let cancel = app.buttons["Done"].firstMatch
        try #require(cancel.waitForExistence(timeout: 5), "file picker didn't open")
        cancel.tap()
        try #require(app.navigationBars["Export to USB"].waitForExistence(timeout: 5))
    }

    @Test func unlinkedSongsEachHaveLocate() throws {
        try openExportSheet()
        #expect(app.staticTexts["Songs Without a File"].waitForExistence(timeout: 5))
        for title in Self.songTitles {
            #expect(locateButton(title).exists, "no Locate… for \(title)")
        }
        #expect(app.staticTexts["Added before files were remembered"].exists)
    }

    @Test func cancellingLocateLeavesDestinationAlone() throws {
        try openExportSheet()
        try #require(destination.waitForExistence(timeout: 5))
        let before = destination.label

        try tapWhenReady(locateButton("Bird Phone"))
        try cancelFilePicker()

        #expect(destination.label == before)
        #expect(locateButton("Bird Phone").exists, "Bird Phone should still need locating")
    }

    /// Opening one picker after the other works both ways round, and neither changes the
    /// destination or links a song.
    @Test func destinationAndLocatePickersAreIndependent() throws {
        try openExportSheet()
        try #require(destination.waitForExistence(timeout: 5))
        let before = destination.label

        try tapWhenReady(app.buttons["export.chooseFolder"])
        try cancelFilePicker()
        #expect(destination.label == before)

        try tapWhenReady(locateButton("Night Shift"))
        try cancelFilePicker()
        #expect(destination.label == before)

        try tapWhenReady(app.buttons["export.chooseFolder"])
        try cancelFilePicker()
        #expect(destination.label == before)
        for title in Self.songTitles {
            #expect(locateButton(title).exists)
        }
    }

    // MARK: - Load bar

    private var loadButton: XCUIElement { app.buttons["selectedTrack.load"] }

    /// Tapping a song shows the Load bar, tapping it again hides it, and loading a song with
    /// no file explains why instead.
    @Test func playlistSongShowsLoadBar() throws {
        try openPlaylist()
        let song = app.staticTexts["Bird Phone"].firstMatch
        try #require(song.waitForExistence(timeout: 5))
        #expect(!loadButton.exists)

        song.tap()
        #expect(loadButton.waitForExistence(timeout: 5))
        #expect(app.buttons["selectedTrack.details"].exists)

        loadButton.tap()
        let alert = app.alerts["No Audio File"]
        try #require(alert.waitForExistence(timeout: 5))
        alert.buttons["OK"].tap()
        try #require(alert.waitForNonExistence(timeout: 5))
        // Nothing was loaded, so the selection is still there.
        #expect(loadButton.exists)

        // Tapping the selected song's row again deselects it. (The bar repeats the title, so
        // tap the table cell rather than the text.)
        app.cells.containing(.staticText, identifier: "Bird Phone").firstMatch.tap()
        #expect(loadButton.waitForNonExistence(timeout: 5))
    }

    @Test func collectionSongShowsLoadBarAndDetails() throws {
        let collection = app.buttons["Collection"].firstMatch
        try #require(collection.waitForExistence(timeout: 5))
        collection.tap()

        let song = app.staticTexts["Night Shift"].firstMatch
        try #require(song.waitForExistence(timeout: 5))
        song.tap()
        try #require(loadButton.waitForExistence(timeout: 5))

        app.buttons["selectedTrack.details"].tap()
        // Song Details is titled with the song.
        #expect(app.navigationBars["Night Shift"].waitForExistence(timeout: 5))
    }
}
