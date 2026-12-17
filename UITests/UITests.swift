////
// Created for Scrubber on 12/15/26
//
// Export sheet: songs added before files were remembered can be located without touching the
// export destination, and the destination and Locate… pickers stay independent.

import Testing
import XCUIAutomation

@MainActor
@Suite("Export to USB")
struct ExportSheetUITests {
    /// Must match `UITestSupport` in the app.
    static let playlistName = "UI Test Playlist"
    static let songTitles = ["Bird Phone", "Night Shift"]

    let app = XCUIApplication()

    init() {
        app.launchArguments = ["-UITestUnlinkedSongs"]
        app.launch()
    }

    /// Goes Playlists → the test playlist → Export to USB, so the playlist is preselected.
    private func openExportSheet() throws {
        let playlists = app.buttons["Playlists"].firstMatch
        try #require(playlists.waitForExistence(timeout: 5))
        playlists.tap()

        let playlist = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", Self.playlistName)).firstMatch
        try #require(playlist.waitForExistence(timeout: 5))
        playlist.tap()

        let export = app.buttons["Export to USB"].firstMatch
        try #require(export.waitForExistence(timeout: 5))
        export.tap()

        try #require(app.navigationBars["Export to USB"].waitForExistence(timeout: 5))
    }

    private var destination: XCUIElement { app.staticTexts["export.destination"] }

    private func locateButton(_ title: String) -> XCUIElement {
        app.buttons["export.locate.\(title)"]
    }

    /// Waits for the system file picker and closes it without choosing anything.
    private func cancelFilePicker() throws {
        let cancel = app.buttons["Cancel"].firstMatch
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

        let locate = locateButton("Bird Phone")
        try #require(locate.waitForExistence(timeout: 5))
        locate.tap()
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

        app.buttons["export.chooseFolder"].tap()
        try cancelFilePicker()
        #expect(destination.label == before)

        locateButton("Night Shift").tap()
        try cancelFilePicker()
        #expect(destination.label == before)

        app.buttons["export.chooseFolder"].tap()
        try cancelFilePicker()
        #expect(destination.label == before)
        for title in Self.songTitles {
            #expect(locateButton(title).exists)
        }
    }
}
