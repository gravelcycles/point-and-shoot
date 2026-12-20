import XCTest

/// The phone held sideways. The camera and the editor stay upright; the photo viewer and
/// its grid turn with the phone (like Photos), keep the photo you were on, and fit their
/// controls on the shorter screen. Every editor tool is run after opening it from a
/// sideways viewer. Seeded photos: 3, the middle one upright (3:4), the others wide (4:3).
///
/// Screenshots are kept (`attach`) and published by CI as the `screenshots` artifact.
final class LandscapeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["-uitest", "-uitest-seed", "3"]
        app.launch()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 15), "camera UI didn't appear")
        XCTAssertTrue(app.staticTexts["roll.seeded"].waitForExistence(timeout: 30), "library wasn't seeded")
    }

    override func tearDown() {
        // The simulator keeps its orientation between tests: leave it upright.
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    // MARK: Helpers

    private var screen: CGRect { app.windows.firstMatch.frame }
    private var isSideways: Bool { screen.width > screen.height }

    /// Waits for the screen to be sideways (or upright), then for the turn to finish.
    @discardableResult
    private func waitUntil(sideways: Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isSideways == sideways {
                Thread.sleep(forTimeInterval: 0.7)
                return isSideways == sideways
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private var photo: XCUIElement { element("viewer.photo") }

    private func openViewer() {
        app.buttons["camera.thumbnail"].tap()
        XCTAssertTrue(app.buttons["viewer.delete"].waitForExistence(timeout: 6), "viewer didn't open")
        XCTAssertTrue(photo.waitForExistence(timeout: 6), "the photo page isn't showing")
    }

    /// The viewer's state (a -uitest probe), e.g. "zoomed=0 pinched=0 dragY=0 last=none sel=2".
    private func viewerProbe() -> String {
        let probe = app.staticTexts.matching(identifier: "viewer.zoomProbe").firstMatch
        return probe.exists ? probe.label : "no probe"
    }

    /// Which photo the viewer is on (0 = oldest).
    private func waitForSelection(_ index: Int, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if viewerProbe().hasSuffix("sel=\(index)") { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return viewerProbe().hasSuffix("sel=\(index)")
    }

    private func turnSideways(file: StaticString = #filePath, line: UInt = #line) {
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitUntil(sideways: true), "the viewer didn't turn sideways: \(screen)", file: file, line: line)
    }

    private func attach(_ name: String) {
        // The whole screen: `app.screenshot()` crops a sideways simulator to a corner.
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The photo page fills the screen exactly: not left between two pages by the turn.
    private func assertPhotoSquarelyOnScreen(file: StaticString = #filePath, line: UInt = #line) {
        let f = photo.frame
        let s = screen
        XCTAssertEqual(f.minX, s.minX, accuracy: 1.5, "the photo sits between pages: \(f) on \(s)", file: file, line: line)
        XCTAssertEqual(f.width, s.width, accuracy: 1.5, "the photo page isn't screen-wide: \(f) on \(s)", file: file, line: line)
        XCTAssertEqual(f.height, s.height, accuracy: 1.5, "the photo page isn't screen-tall: \(f) on \(s)", file: file, line: line)
    }

    private func hittable(_ id: String, file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        let el = element(id)
        XCTAssertTrue(el.waitForExistence(timeout: 3), "\(id) missing", file: file, line: line)
        XCTAssertTrue(el.isHittable, "\(id) can't be tapped: \(el.frame)", file: file, line: line)
        XCTAssertTrue(screen.contains(el.frame), "\(id) is off screen: \(el.frame) on \(screen)", file: file, line: line)
        return el.frame
    }

    /// Sideways, the viewer's controls are two thin rows: buttons and the photo's details
    /// along the top, grid · filmstrip · Edit · Export along the bottom. Nothing overlaps,
    /// and nothing sits under the camera housing.
    private func assertSidewaysControlsFit(file: StaticString = #filePath, line: UInt = #line) {
        let s = screen
        let top = ["viewer.close", "viewer.share", "viewer.more", "viewer.keep", "viewer.delete"]
            .map { hittable($0, file: file, line: line) }
        for (a, b) in zip(top, top.dropFirst()) {
            XCTAssertLessThanOrEqual(a.maxX, b.minX + 1, "top buttons overlap: \(a) vs \(b)", file: file, line: line)
            XCTAssertEqual(a.midY, b.midY, accuracy: 2, "top buttons aren't one row", file: file, line: line)
        }
        XCTAssertLessThan(top[0].maxY, s.height * 0.25, "the top row is too tall: \(top[0])", file: file, line: line)
        // Clear of the Dynamic Island / notch, which is at a side when sideways.
        XCTAssertGreaterThanOrEqual(top[0].minX, 40, "Close is under the camera housing: \(top[0])", file: file, line: line)
        XCTAssertLessThanOrEqual(top.last!.maxX, s.width - 40, "Delete is under the camera housing", file: file, line: line)
        // The photo's details sit in the top row, between the buttons. (The bar's own
        // identifier covers its parts', so this finds its first part.)
        let badge = element("viewer.info")
        XCTAssertTrue(badge.waitForExistence(timeout: 3), "no photo details", file: file, line: line)
        XCTAssertGreaterThan(badge.frame.minX, top[1].maxX, "details overlap Share", file: file, line: line)
        XCTAssertLessThan(badge.frame.maxY, s.height * 0.25, "details aren't in the top row: \(badge.frame)", file: file, line: line)

        let bottom = ["viewer.grid", "viewer.edit", "viewer.export"].map { hittable($0, file: file, line: line) }
        for (a, b) in zip(bottom, bottom.dropFirst()) {
            XCTAssertLessThanOrEqual(a.maxX, b.minX + 1, "bottom buttons overlap: \(a) vs \(b)", file: file, line: line)
            XCTAssertEqual(a.midY, b.midY, accuracy: 6, "bottom buttons aren't one row", file: file, line: line)
        }
        XCTAssertGreaterThan(bottom[0].minY, s.height * 0.7, "the bottom row is too tall: \(bottom[0])", file: file, line: line)
        // The filmstrip runs between the grid button and Edit, on the same row.
        let cells = app.descendants(matching: .any).matching(identifier: "viewer.filmstrip.cell")
        XCTAssertGreaterThan(cells.count, 0, "no filmstrip", file: file, line: line)
        let strip = cells.firstMatch.frame
        XCTAssertEqual(strip.midY, bottom[0].midY, accuracy: 8, "the filmstrip isn't on the bottom row: \(strip)", file: file, line: line)
    }

    // MARK: Camera

    /// The camera stays upright held sideways (its icons turn instead), and so does the
    /// camera you come back to.
    func testCameraStaysUprightHeldSideways() {
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(isSideways, "the camera turned sideways: \(screen)")
        XCTAssertTrue(app.buttons["strip.ev"].isHittable)
        XCTAssertTrue(app.buttons["camera.thumbnail"].isHittable)
        attach("camera-held-sideways")
    }

    // MARK: Viewer

    /// The viewer turns sideways with the phone, keeps the photo you were on squarely on
    /// screen, pages one photo at a time, zooms, and fits its controls; turning back
    /// upright keeps the photo too.
    func testViewerTurnsSidewaysKeepingThePhoto() {
        openViewer()
        XCTAssertTrue(waitForSelection(2), "didn't open on the newest photo: \(viewerProbe())")
        // The upright (3:4) photo in the middle.
        photo.swipeRight()
        XCTAssertTrue(waitForSelection(1), "swiping didn't go to the older photo: \(viewerProbe())")
        attach("viewer-upright")

        turnSideways()
        XCTAssertTrue(waitForSelection(1), "turning sideways lost the photo: \(viewerProbe())")
        assertPhotoSquarelyOnScreen()
        assertSidewaysControlsFit()
        attach("viewer-sideways-upright-photo")

        // Swiping pages one photo at a time.
        photo.swipeLeft()
        XCTAssertTrue(waitForSelection(2), "swiping sideways didn't page: \(viewerProbe())")
        assertPhotoSquarelyOnScreen()
        attach("viewer-sideways-wide-photo")
        photo.swipeRight()
        photo.swipeRight()
        XCTAssertTrue(waitForSelection(0), "swiping back didn't page: \(viewerProbe())")
        assertPhotoSquarelyOnScreen()

        // A tap hides the controls; another brings them back.
        photo.tap()
        let close = app.buttons["viewer.close"]
        var deadline = Date().addingTimeInterval(3)
        while close.exists && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertFalse(close.exists, "a tap didn't hide the controls")
        attach("viewer-sideways-controls-hidden")
        photo.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 3), "a second tap didn't bring the controls back")

        // Zoomed in, the Crop button shows under the top row; double-tap goes back to fit.
        photo.pinch(withScale: 3, velocity: 2)
        let crop = app.buttons["viewer.zoomCrop"]
        XCTAssertTrue(crop.waitForExistence(timeout: 4), "no Crop button when zoomed in sideways (\(viewerProbe()))")
        XCTAssertGreaterThan(crop.frame.minY, app.buttons["viewer.delete"].frame.maxY - 1,
                             "the Crop button overlaps the top row: \(crop.frame)")
        XCTAssertTrue(screen.contains(crop.frame), "the Crop button is off screen: \(crop.frame)")
        photo.doubleTap()
        deadline = Date().addingTimeInterval(3)
        while !viewerProbe().hasPrefix("zoomed=0") && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertTrue(viewerProbe().hasPrefix("zoomed=0"), "double-tap didn't go back to fit: \(viewerProbe())")

        // The filmstrip picks a photo sideways too.
        let cells = app.descendants(matching: .any).matching(identifier: "viewer.filmstrip.cell")
        XCTAssertEqual(cells.count, 3)
        cells.element(boundBy: 2).tap()
        XCTAssertTrue(waitForSelection(2), "the filmstrip didn't pick the photo: \(viewerProbe())")

        // Upright again: same photo, squarely on screen.
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil(sideways: false), "the viewer didn't turn back upright: \(screen)")
        XCTAssertTrue(waitForSelection(2), "turning upright lost the photo: \(viewerProbe())")
        assertPhotoSquarelyOnScreen()
        _ = hittable("viewer.edit")
    }

    /// Keep, Delete (with Undo) and the ⋯ menu work sideways.
    func testViewerActionsWorkSideways() {
        openViewer()
        turnSideways()
        app.buttons["viewer.keep"].tap()
        XCTAssertTrue(app.staticTexts["Kept"].waitForExistence(timeout: 3), "Keep didn't tag the photo")
        app.buttons["viewer.more"].tap()
        XCTAssertTrue(app.buttons["Copy Grade"].waitForExistence(timeout: 3), "the ⋯ menu didn't open sideways")
        app.buttons["Copy Grade"].tap()
        XCTAssertTrue(app.staticTexts["Grade copied"].waitForExistence(timeout: 3))
        app.buttons["viewer.delete"].tap()
        let confirm = app.buttons["Move to Trash"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "deleting didn't ask first")
        confirm.tap()
        let undo = app.buttons["viewer.undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 4), "no Undo after trashing sideways")
        attach("viewer-sideways-deleted")
        undo.tap()
        Thread.sleep(forTimeInterval: 1.2)   // the photo comes back and the pager lands on it
        XCTAssertTrue(isSideways, "deleting turned the viewer upright")
        assertPhotoSquarelyOnScreen()
    }

    /// Pulling the photo down sideways goes back to the camera, upright; opening the
    /// viewer again while still holding the phone sideways turns it sideways again.
    func testSwipingDownSidewaysReturnsToAnUprightCamera() {
        openViewer()
        turnSideways()
        let start = photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 260)),
                    withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 4), "pulling down didn't close the viewer")
        XCTAssertTrue(waitUntil(sideways: false), "the camera came back sideways: \(screen)")
        XCTAssertTrue(app.buttons["strip.ev"].isHittable, "the camera's controls can't be tapped")
        XCTAssertTrue(app.buttons["camera.thumbnail"].isHittable)
        attach("camera-after-sideways-viewer")
        // Still held sideways: the viewer opens and turns again.
        openViewer()
        XCTAssertTrue(waitUntil(sideways: true), "reopening the viewer held sideways didn't turn it: \(screen)")
        assertPhotoSquarelyOnScreen()
        app.buttons["viewer.close"].tap()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 4))
        XCTAssertTrue(waitUntil(sideways: false), "Close left the camera sideways: \(screen)")
    }

    // MARK: Grid

    /// The grid turns sideways with more photos per row; selecting and opening a photo work.
    func testGridTurnsSidewaysWithMorePhotosPerRow() {
        openViewer()
        turnSideways()
        app.buttons["viewer.grid"].tap()
        XCTAssertTrue(app.buttons["grid.select"].waitForExistence(timeout: 4), "the grid didn't open sideways")
        let cells = app.descendants(matching: .any).matching(identifier: "grid.cell")
        XCTAssertEqual(cells.count, 3)
        let frames = (0..<3).map { cells.element(boundBy: $0).frame }
        XCTAssertEqual(frames[0].minY, frames[2].minY, accuracy: 1, "three photos don't fit one row sideways: \(frames)")
        XCTAssertLessThan(frames[0].width, screen.width / 6, "sideways cells are as big as upright ones: \(frames[0])")
        for f in frames { XCTAssertTrue(screen.contains(f), "a grid cell is off screen: \(f)") }
        attach("grid-sideways")

        app.buttons["grid.select"].tap()
        XCTAssertTrue(app.buttons["grid.cancel"].waitForExistence(timeout: 3))
        cells.element(boundBy: 0).tap()
        cells.element(boundBy: 1).tap()
        let selection = app.staticTexts.matching(identifier: "grid.selection").firstMatch
        let deadline = Date().addingTimeInterval(3)
        while selection.label != "2" && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(selection.label, "2", "taps didn't select sideways")
        app.buttons["grid.cancel"].tap()

        // Opening a photo from the grid keeps the viewer sideways, on that photo.
        cells.element(boundBy: 0).tap()
        XCTAssertTrue(waitForSelection(0), "the grid didn't open the photo: \(viewerProbe())")
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 3))
        XCTAssertTrue(isSideways, "opening a photo from the grid turned upright")
        assertPhotoSquarelyOnScreen()

        // The grid's camera button: back to an upright camera.
        app.buttons["viewer.grid"].tap()
        let camera = app.buttons["grid.camera"]
        XCTAssertTrue(camera.waitForExistence(timeout: 4))
        camera.tap()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 4))
        XCTAssertTrue(waitUntil(sideways: false), "the grid's camera button left the camera sideways: \(screen)")
    }

    // MARK: Editor

    /// Edit from a sideways viewer: the screen turns upright first and the editor opens
    /// upright; turning the phone while editing changes nothing; every tool works (Looks,
    /// Tone, Color, Film, Mask, Texture, Crop, Undo); Save goes back to the viewer, which
    /// turns sideways again; Close goes back to an upright camera.
    func testEveryEditorToolWorksOpenedFromASidewaysViewer() {
        openViewer()
        turnSideways()
        app.buttons["viewer.edit"].tap()
        let save = app.buttons["editor.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8), "the editor didn't open from a sideways viewer")
        XCTAssertFalse(isSideways, "the editor opened sideways: \(screen)")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(element("editor.canvas").exists, "no photo in the editor")

        // Turning the phone the other way while editing: still upright.
        XCUIDevice.shared.orientation = .landscapeRight
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(isSideways, "the editor turned sideways: \(screen)")
        attach("editor-phone-held-sideways")

        // Header fits.
        for id in ["editor.cancel", "editor.undo", "editor.histogram.toggle", "editor.more", "editor.save"] {
            _ = hittable(id)
        }
        let undo = app.buttons["editor.undo"]
        XCTAssertFalse(undo.isEnabled, "opening the editor made an edit")

        // Tone: drag Exposure.
        app.buttons["editor.tool.tone"].tap()
        let exposure = element("editor.slider.exposure")
        XCTAssertTrue(exposure.waitForExistence(timeout: 3), "Tone shows no Exposure slider")
        exposure.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: exposure.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.75)))
        XCTAssertTrue(undo.isEnabled, "dragging Exposure made no edit")

        // Looks: a film look.
        app.buttons["editor.tool.looks"].tap()
        let phromagraph = app.buttons["Phromagraph"]
        XCTAssertTrue(phromagraph.waitForExistence(timeout: 3), "Phromagraph look missing")
        phromagraph.tap()

        // Tone → Curve: a dragged point sticks.
        app.buttons["editor.tool.tone"].tap()
        let curveTab = app.buttons["editor.sub.toneCurve"]
        XCTAssertTrue(curveTab.waitForExistence(timeout: 3), "Tone has no Curve tab")
        curveTab.tap()
        let curve = element("editor.curve.canvas")
        XCTAssertTrue(curve.waitForExistence(timeout: 3), "no tone curve")
        curve.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: curve.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
        XCTAssertTrue(app.buttons["editor.curve.reset"].waitForExistence(timeout: 3), "dragging the curve made no edit")

        // Color: Balance and Mixer.
        app.buttons["editor.tool.color"].tap()
        XCTAssertTrue(app.buttons["editor.sub.balance"].waitForExistence(timeout: 3), "Color has no Balance")
        app.buttons["editor.sub.mixer"].tap()

        // Film: Printer Lights (a film look is on).
        app.buttons["editor.tool.film"].tap()
        XCTAssertTrue(app.buttons["editor.sub.printer"].waitForExistence(timeout: 3), "Film has no Printer Lights")

        // Texture: Grain.
        app.buttons["editor.tool.texture"].tap()
        XCTAssertTrue(app.buttons["editor.sub.grain"].waitForExistence(timeout: 3), "Texture has no Grain")

        // Mask: a radial mask, its Exposure dragged.
        app.buttons["editor.tool.mask"].tap()
        let radial = app.buttons["editor.mask.add.radial"]
        XCTAssertTrue(radial.waitForExistence(timeout: 3), "Radial mask creator missing")
        if radial.frame.maxX > screen.width - 10 { app.buttons["editor.mask.add.people"].swipeLeft() }
        radial.tap()
        XCTAssertTrue(app.buttons["editor.mask.pill.0"].waitForExistence(timeout: 3), "the mask wasn't added")
        let maskExposure = element("editor.slider.maskExposure")
        XCTAssertTrue(maskExposure.waitForExistence(timeout: 3), "Mask Exposure slider missing")
        maskExposure.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: maskExposure.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.75)))
        attach("editor-mask")

        // Crop: a corner drag crops, Reset brings the whole photo back.
        app.buttons["editor.tool.crop"].tap()
        XCTAssertTrue(app.buttons["crop.rotate"].waitForExistence(timeout: 4), "the Crop panel didn't show")
        Thread.sleep(forTimeInterval: 1.2)   // the opening animation
        let handle = element("crop.handle.topLeft")
        if handle.waitForExistence(timeout: 3) {
            let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.15, thenDragTo: start.withOffset(CGVector(dx: 60, dy: 50)))
            let reset = app.buttons["crop.reset"]
            XCTAssertTrue(reset.waitForExistence(timeout: 3), "dragging the corner didn't crop")
            Thread.sleep(forTimeInterval: 1.2)
            reset.tap()
        }
        app.buttons["crop.rotate"].tap()
        Thread.sleep(forTimeInterval: 1.0)
        attach("editor-crop-turned")

        // Undo steps back; the editor is still upright.
        undo.tap()
        XCTAssertFalse(isSideways, "the editor turned sideways: \(screen)")

        // Save: back on the viewer, which turns sideways again (the phone still is).
        save.tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "Save didn't close the editor")
        XCTAssertTrue(waitUntil(sideways: true, timeout: 6), "the viewer didn't turn sideways after editing: \(screen)")
        assertPhotoSquarelyOnScreen()
        attach("viewer-sideways-after-edit")

        // Editing again, then Cancel: same dance, no edit kept.
        app.buttons["viewer.edit"].tap()
        let cancel = app.buttons["editor.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 8), "the editor didn't open a second time")
        XCTAssertFalse(isSideways, "the editor opened sideways the second time: \(screen)")
        cancel.tap()
        if app.buttons["Discard Changes"].waitForExistence(timeout: 1) { app.buttons["Discard Changes"].tap() }
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "Cancel didn't close the editor")
        XCTAssertTrue(waitUntil(sideways: true, timeout: 6), "the viewer didn't turn sideways after Cancel: \(screen)")

        // Close: an upright camera.
        app.buttons["viewer.close"].tap()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 4))
        XCTAssertTrue(waitUntil(sideways: false), "the camera came back sideways: \(screen)")
    }
}
