import XCTest

/// Albums and tries: the heart puts a photo in Favorites; a try puts a look on every photo
/// of an album as a second edit; Compare shows two edits side by side; selecting photos in
/// the grid and tapping Album makes a new album, opened ready for a try.
final class AlbumTryTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uitest", "-uitest-seed", "3"]
        app.launch()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 15), "camera UI didn't appear")
        XCTAssertTrue(app.staticTexts["roll.seeded"].waitForExistence(timeout: 30), "library wasn't seeded")
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func elements(_ id: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: id)
    }

    private func openViewer() {
        app.buttons["camera.thumbnail"].tap()
        XCTAssertTrue(app.buttons["viewer.delete"].waitForExistence(timeout: 6), "viewer didn't open")
    }

    private func waitForCount(_ query: XCUIElementQuery, _ expected: Int, timeout: TimeInterval = 6) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if query.count == expected { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return query.count == expected
    }

    /// The owner: the heart "only updates when you're scrolling through photos". A tap must
    /// redraw the icon itself (pixels, not just its label), with no swipe; Keep too.
    func testHeartAndKeepRedrawTheMomentTheyAreTapped() {
        openViewer()
        for (id, on) in [("viewer.favorite", "Unfavorite"), ("viewer.keep", nil as String?)] {
            let button = app.buttons[id]
            XCTAssertTrue(button.waitForExistence(timeout: 3), "no \(id)")
            let before = button.screenshot().pngRepresentation
            button.tap()
            if let on { XCTAssertEqual(button.label, on) }
            Thread.sleep(forTimeInterval: 0.6)   // past the crossfade
            let after = button.screenshot().pngRepresentation
            XCTAssertNotEqual(before, after, "\(id) didn't redraw after the tap")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(id) after tap"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    func testHeartAFavoriteThenTryALookOnFavoritesAndCompare() {
        openViewer()
        let heart = app.buttons["viewer.favorite"]
        XCTAssertTrue(heart.waitForExistence(timeout: 3), "the viewer has no heart")
        heart.tap()
        XCTAssertTrue(app.staticTexts["Added to Favorites — and kept"].waitForExistence(timeout: 3),
                      "hearting didn't say it was added")
        XCTAssertEqual(heart.label, "Unfavorite")

        app.buttons["viewer.grid"].tap()
        let albums = app.buttons["grid.albums"]
        XCTAssertTrue(albums.waitForExistence(timeout: 4), "the grid has no Albums button")
        albums.tap()
        let favorites = element("albums.favorites")
        XCTAssertTrue(favorites.waitForExistence(timeout: 4), "Albums doesn't list Favorites")
        favorites.tap()

        let tiles = elements("album.tile")
        XCTAssertTrue(waitForCount(tiles, 1), "Favorites should hold the hearted photo, has \(tiles.count)")
        XCTAssertTrue(element("album.edit.main").exists, "no Main in the edit strip")
        XCTAssertFalse(element("album.compare").isEnabled, "Compare needs a try to compare with")

        element("album.newTry").tap()
        let noir = element("album.newTry.noir")
        XCTAssertTrue(noir.waitForExistence(timeout: 4), "New Try doesn't list looks")
        noir.tap()
        let chip = element("album.try.Noir")
        XCTAssertTrue(chip.waitForExistence(timeout: 4), "the new try isn't in the strip")
        XCTAssertTrue(chip.isSelected, "the new try isn't the edit showing")
        XCTAssertTrue(waitForCount(tiles, 1))

        // Tap the tile in Try mode to open full screen and verify camera reel & zoom work.
        tiles.element(boundBy: 0).tap()
        let photo = element("album.photo")
        XCTAssertTrue(photo.waitForExistence(timeout: 4), "full-screen try photo didn't appear")
        let reelCells = elements("album.filmstrip.cell")
        XCTAssertTrue(waitForCount(reelCells, 1), "camera reel didn't appear in full-screen album/try view")
        let probe = element("album.zoomProbe")
        XCTAssertTrue(probe.waitForExistence(timeout: 3), "zoom probe didn't appear")
        XCTAssertTrue(probe.label.contains("zoomed=0"), "expected 1x initially, got: \(probe.label)")

        photo.doubleTap()
        let zoomedDeadline = Date().addingTimeInterval(3)
        while Date() < zoomedDeadline && !probe.label.contains("zoomed=1") {
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTAssertTrue(probe.label.contains("zoomed=1"), "double-tap didn't zoom in Try mode: \(probe.label)")

        // Double-tap again to zoom back to 1x, then return to grid.
        photo.doubleTap()
        let resetDeadline = Date().addingTimeInterval(3)
        while Date() < resetDeadline && !probe.label.contains("zoomed=0") {
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTAssertTrue(probe.label.contains("zoomed=0"), "second double-tap didn't reset zoom: \(probe.label)")
        element("album.grid").tap()
        XCTAssertTrue(waitForCount(tiles, 1))

        element("album.compare").tap()
        XCTAssertTrue(element("compare.done").waitForExistence(timeout: 4), "Compare didn't open")
        XCTAssertGreaterThanOrEqual(elements("compare.side").count, 2, "Compare should show two edits")
        XCTAssertTrue(element("compare.first").exists && element("compare.second").exists)
        element("compare.done").tap()

        // Tapping Export in an album must open the export menu (with Photos Album choice)
        // instead of silently auto-exporting straight to Photos.
        let exportButton = element("album.export")
        XCTAssertTrue(exportButton.waitForExistence(timeout: 3), "album has no Export button")
        exportButton.tap()
        let toAlbum = app.buttons["Save to Photos Album…"]
        XCTAssertTrue(toAlbum.waitForExistence(timeout: 4), "tapping album Export didn't offer Save to Photos Album…")
        XCTAssertTrue(app.buttons["Save to Photos"].exists, "tapping album Export didn't offer Save to Photos")
        XCTAssertTrue(app.buttons["Save as JPEG"].exists, "tapping album Export didn't offer Save as JPEG")
        toAlbum.tap()
        let pickerCancel = element("albumPicker.cancel")
        XCTAssertTrue(pickerCancel.waitForExistence(timeout: 4), "Save to Photos Album… didn't open AlbumPickerSheet")
        pickerCancel.tap()

        // Main again, then the try is still there to come back to.
        element("album.edit.main").tap()
        XCTAssertTrue(element("album.edit.main").isSelected)
        XCTAssertTrue(chip.exists, "the try went away")
    }

    func testSelectingPhotosAndTappingAlbumMakesANewAlbum() {
        openViewer()
        app.buttons["viewer.grid"].tap()
        XCTAssertTrue(app.buttons["grid.select"].waitForExistence(timeout: 4))
        app.buttons["grid.select"].tap()
        let cells = elements("grid.cell")
        XCTAssertGreaterThanOrEqual(cells.count, 3)
        // Wide, upright, wide (the seed alternates them), as in the owner's Favorites.
        for k in 0..<3 { cells.element(boundBy: k).tap() }

        let add = element("grid.addToAlbum")
        XCTAssertTrue(add.waitForExistence(timeout: 3), "the selection dock has no Album")
        add.tap()
        let new = element("addToAlbum.new")
        XCTAssertTrue(new.waitForExistence(timeout: 4), "Add to Album has no New Album")
        new.tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3), "New Album didn't ask for a name")
        field.typeText("Trip")
        app.alerts.buttons["Create"].tap()

        let tiles = elements("album.tile")
        XCTAssertTrue(waitForCount(tiles, 3), "the new album should open with the 3 photos, has \(tiles.count)")
        XCTAssertTrue(app.navigationBars["Trip"].exists, "the album isn't called Trip")
        // The owner: photos "stacked on top of each other". Every tile is a square in its own
        // cell: none overlaps another.
        let frames = (0..<3).map { tiles.element(boundBy: $0).frame }
        for (i, f) in frames.enumerated() {
            XCTAssertEqual(f.width, f.height, accuracy: 1.5, "tile \(i) isn't square: \(f)")
            for g in frames[(i + 1)...] {
                XCTAssertFalse(f.insetBy(dx: 1, dy: 1).intersects(g.insetBy(dx: 1, dy: 1)), "tiles overlap: \(f) and \(g)")
            }
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "album grid"
        shot.lifetime = .keepAlways
        self.add(shot)   // `add` here is the Album button
        element("album.done").tap()

        // It's in Albums, after Favorites.
        app.buttons["grid.albums"].tap()
        XCTAssertTrue(element("albums.album").waitForExistence(timeout: 4), "Trip isn't in Albums")
        XCTAssertTrue(app.staticTexts["Trip"].exists)
    }
}
