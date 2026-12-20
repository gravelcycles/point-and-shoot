import XCTest

/// The app's own library (`ShotStore`) seeded with generated shots: opening the viewer,
/// the filmstrip, Keep, trash with Undo, the grid's batch trash and restoring from the Trash.
/// No Photos permission is involved: shots live in the app until they're exported.
final class LibraryFlowTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uitest", "-uitest-seed", "3"]
        app.launch()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 15), "camera UI didn't appear")
        XCTAssertTrue(app.staticTexts["roll.seeded"].waitForExistence(timeout: 30), "library wasn't seeded")
        XCTAssertTrue(waitForRollCount(3), "expected 3 seeded shots, have \(rollCount())")
    }

    private func rollCount() -> Int {
        let probe = app.staticTexts.matching(identifier: "roll.count").firstMatch
        guard probe.exists else { return -1 }
        return Int(probe.label) ?? -1
    }

    private func waitForRollCount(_ expected: Int, timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if rollCount() == expected { return true }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return rollCount() == expected
    }

    /// Deletes ask first ("are you sure?"): confirm.
    private func confirmMoveToTrash() {
        let confirm = app.buttons["Move to Trash"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "deleting didn't ask first")
        confirm.tap()
    }

    private func openViewer() {
        app.buttons["camera.thumbnail"].tap()
        XCTAssertTrue(app.buttons["viewer.delete"].waitForExistence(timeout: 6), "viewer didn't open")
    }

    func testThumbnailOpensTheViewerAndCloseReturnsToTheCamera() {
        openViewer()
        app.buttons["viewer.close"].tap()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 4))
    }

    /// The grid is its own screen (opened from the viewer's bottom-left button), and its
    /// camera button goes straight back to shooting.
    func testGridIsAScreenWithAWayBackToTheCamera() {
        openViewer()
        app.buttons["viewer.grid"].tap()
        let camera = app.buttons["grid.camera"]
        XCTAssertTrue(camera.waitForExistence(timeout: 4), "the grid has no camera button")
        let cells = app.descendants(matching: .any).matching(identifier: "grid.cell")
        XCTAssertEqual(cells.count, 3)
        camera.tap()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 4), "the grid's camera button didn't return to the camera")
    }

    /// One photo's ⋯ menu offers what the grid's Select menu does.
    func testViewerMoreMenuOffersGradeAndArchive() {
        openViewer()
        app.buttons["viewer.more"].tap()
        // Menu items, by their titles.
        XCTAssertTrue(app.buttons["Copy Grade"].waitForExistence(timeout: 3), "no Copy Grade")
        XCTAssertTrue(app.buttons["Paste Grade"].exists, "no Paste Grade")
        XCTAssertTrue(app.buttons["Archive RAW…"].exists, "no Archive RAW")
        app.buttons["Copy Grade"].tap()
        XCTAssertTrue(app.staticTexts["Grade copied"].waitForExistence(timeout: 3))
    }

    func testTrashFromTheViewerAndUndo() {
        openViewer()
        let before = rollCount()
        app.buttons["viewer.delete"].tap()
        confirmMoveToTrash()
        XCTAssertTrue(waitForRollCount(before - 1), "The photo wasn't trashed (\(before) → \(rollCount()))")
        // The viewer stays usable, on a neighbouring photo.
        XCTAssertTrue(app.buttons["viewer.delete"].isEnabled)
        XCTAssertTrue(app.staticTexts["Deleted"].waitForExistence(timeout: 3), "no Deleted confirmation after async trash")
        let undo = app.buttons["viewer.undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 3), "no Undo after trashing")
        undo.tap()
        XCTAssertTrue(waitForRollCount(before), "Undo didn't bring the photo back")
    }

    func testTrashingEveryPhotoLeavesAnEmptyViewer() {
        openViewer()
        for _ in 0..<3 {
            app.buttons["viewer.delete"].tap()
            confirmMoveToTrash()
            Thread.sleep(forTimeInterval: 0.4)
        }
        XCTAssertTrue(waitForRollCount(0))
        XCTAssertTrue(app.staticTexts["No photos yet"].waitForExistence(timeout: 3))
    }

    func testFilmstripShowsEveryShotAndKeepTags() {
        openViewer()
        let cells = app.descendants(matching: .any).matching(identifier: "viewer.filmstrip.cell")
        XCTAssertTrue(cells.firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(cells.count, 3)
        cells.element(boundBy: 2).tap()
        app.buttons["viewer.keep"].tap()
        XCTAssertTrue(app.staticTexts["Kept"].waitForExistence(timeout: 3), "Keep didn't tag the photo")
    }

    // MARK: Zoom

    /// The viewer's zoom state, as the app sees it (a -uitest probe).
    private func zoomProbe() -> String {
        let probe = app.staticTexts.matching(identifier: "viewer.zoomProbe").firstMatch
        return probe.exists ? probe.label : "no probe"
    }

    /// The viewer's recent gesture decisions (readable from the camera screen too).
    private func viewerEvents() -> String {
        let probe = app.staticTexts.matching(identifier: "viewer.events").firstMatch
        return probe.exists ? probe.label : "no probe"
    }

    func testPinchZoomInTheViewerPansInsteadOfDismissing() {
        openViewer()
        let photo = app.descendants(matching: .any).matching(identifier: "viewer.photo").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 6), "the photo page isn't zoomable")
        photo.pinch(withScale: 3, velocity: 2)
        Thread.sleep(forTimeInterval: 0.8)
        let afterZoom = zoomProbe()
        XCTAssertTrue(afterZoom.hasPrefix("zoomed=1"), "pinching didn't zoom: \(afterZoom)")
        // Zoomed in, a downward drag moves around the photo; it mustn't close the viewer.
        photo.swipeDown()
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(app.buttons["viewer.close"].exists, "a drag while zoomed dismissed the viewer (\(afterZoom))")
        // Double-tap back to fit.
        photo.doubleTap()
        Thread.sleep(forTimeInterval: 0.8)
        let afterFit = zoomProbe()
        XCTAssertTrue(afterFit.hasPrefix("zoomed=0"), "double-tap didn't go back to fit: \(afterFit)")
        // Hide the controls with a tap first: XCUITest starts a pinch-in at the corners of
        // the element, which would land on the close button in the top bar.
        photo.tap()
        let close = app.buttons["viewer.close"]
        var deadline = Date().addingTimeInterval(3)
        while close.exists && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertFalse(close.exists, "a single tap didn't hide the controls (\(zoomProbe()))")
        // Pinching in below fit bounces back. The top finger moves down the screen, but it's
        // a pinch, not a swipe-down: the viewer stays open.
        photo.pinch(withScale: 0.5, velocity: -2)
        Thread.sleep(forTimeInterval: 1)
        // The viewer's own probe exists only while the viewer is up (the camera screen can
        // stay in the accessibility tree underneath a full-screen cover).
        let viewerOpen = app.staticTexts.matching(identifier: "viewer.zoomProbe").firstMatch.exists
        XCTAssertTrue(viewerOpen, "pinching in at fit closed the viewer (before: \(afterFit); events: \(viewerEvents()))")
        XCTAssertTrue(photo.exists, "the photo vanished after pinching in at fit (\(zoomProbe()); events: \(viewerEvents()))")
        // Tap brings the controls back, and they work.
        photo.tap()
        let trash = app.buttons["viewer.delete"]
        deadline = Date().addingTimeInterval(3)
        while !(trash.exists && trash.isHittable) && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertTrue(trash.exists && trash.isHittable, "controls didn't come back (\(zoomProbe()))")
    }

    func testPinchZoomInTheEditorDoesNotAdjustAnything() {
        openViewer()
        app.buttons["viewer.edit"].tap()
        let canvas = app.descendants(matching: .any).matching(identifier: "editor.canvas").firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 8), "editor didn't open")
        let tone = app.buttons["editor.tool.tone"]
        XCTAssertTrue(tone.waitForExistence(timeout: 4))
        tone.tap()
        Thread.sleep(forTimeInterval: 2)   // the photo finishes loading; zoom turns on
        canvas.pinch(withScale: 3, velocity: 2)
        canvas.swipeLeft()                  // one finger pans while zoomed
        canvas.doubleTap()
        canvas.doubleTap()
        canvas.pinch(withScale: 0.6, velocity: -2)
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(app.state, .runningForeground)
        // Zooming is not an edit: nothing to undo.
        let undo = app.buttons["editor.undo"]
        XCTAssertTrue(undo.exists)
        XCTAssertFalse(undo.isEnabled, "pinch-zooming changed the edit")
    }

    func testEditorSubTabsSlidersAndSave() {
        openViewer()
        app.buttons["viewer.edit"].tap()
        XCTAssertTrue(app.buttons["editor.tool.tone"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 1.5)
        app.buttons["editor.tool.tone"].tap()
        let exposure = app.descendants(matching: .any).matching(identifier: "editor.slider.exposure").firstMatch
        XCTAssertTrue(exposure.waitForExistence(timeout: 3), "Tone shows no Exposure slider")
        exposure.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: exposure.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.75)))
        XCTAssertTrue(app.buttons["editor.undo"].isEnabled, "dragging the slider made no edit")
        // ⓘ explains the tab's controls.
        app.buttons["editor.info"].tap()
        // The card is titled after the tab (Exposure, on Original: no "together" section).
        XCTAssertTrue(app.navigationBars["Exposure"].waitForExistence(timeout: 3), "no ⓘ card")
        app.buttons["Done"].firstMatch.tap()
        // Every tool's sub-tabs exist.
        app.buttons["editor.tool.color"].tap()
        XCTAssertTrue(app.buttons["editor.sub.balance"].waitForExistence(timeout: 2))
        app.buttons["editor.sub.mixer"].tap()
        app.buttons["editor.tool.texture"].tap()
        XCTAssertTrue(app.buttons["editor.sub.grain"].waitForExistence(timeout: 2))
        app.buttons["editor.tool.crop"].tap()
        app.buttons["editor.tool.looks"].tap()
        // ✓ saves and closes; the viewer is back.
        app.buttons["editor.save"].tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "✓ didn't close the editor")
    }

    /// Double-tapping a sub-tab pill puts every slider in it back to its default (Balance:
    /// Warmth and Tint) as one Undo step. An untouched pill, and the tool tabs, do nothing.
    func testDoubleTappingASubTabPillResetsItsSliders() {
        openViewer()
        app.buttons["viewer.edit"].tap()
        let save = app.buttons["editor.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 10)
        let undo = app.buttons["editor.undo"]
        app.buttons["editor.tool.color"].tap()
        let balance = app.buttons["editor.sub.balance"]
        XCTAssertTrue(balance.waitForExistence(timeout: 3), "Color has no Balance")
        balance.doubleTap()
        XCTAssertFalse(undo.isEnabled, "double-tapping an untouched pill made an edit")

        let warmth = app.descendants(matching: .any).matching(identifier: "editor.slider.warmth").firstMatch
        let tint = app.descendants(matching: .any).matching(identifier: "editor.slider.tint").firstMatch
        XCTAssertTrue(warmth.waitForExistence(timeout: 3) && tint.exists, "Balance has no Warmth and Tint")
        let warmthDefault = warmth.value as? String
        let tintDefault = tint.value as? String
        warmth.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: warmth.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.75)))
        tint.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: tint.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.75)))
        XCTAssertNotEqual(warmth.value as? String, warmthDefault, "dragging Warmth didn't change it")
        XCTAssertNotEqual(tint.value as? String, tintDefault, "dragging Tint didn't change it")

        // The tool tab isn't a pill: double-tapping it resets nothing.
        app.buttons["editor.tool.color"].doubleTap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertNotEqual(warmth.value as? String, warmthDefault, "double-tapping the Color tool reset Warmth")

        balance.doubleTap()
        let reset = NSPredicate { _, _ in
            warmth.value as? String == warmthDefault && tint.value as? String == tintDefault
        }
        let resetDone = expectation(for: reset, evaluatedWith: nil)
        wait(for: [resetDone], timeout: 3)

        // One Undo step brings both back.
        undo.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertNotEqual(warmth.value as? String, warmthDefault, "Undo didn't bring Warmth back")
        XCTAssertNotEqual(tint.value as? String, tintDefault, "Undo didn't bring Tint back")
    }

    /// Tone has no duplicated Sky, Light or Whites/Blacks; Film tool shows on film looks with
    /// Printer Lights; + More opens only for the current tool and auto-closes on panel switch.
    func testFilmToolAndAutoClosingMoreAndRemovedToneTabs() {
        openViewer()
        app.buttons["viewer.edit"].tap()
        let save = app.buttons["editor.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 10)
        // Pick a film look so the Film tool unlocks its darkroom tabs.
        let phromagraph = app.buttons["Phromagraph"]
        XCTAssertTrue(phromagraph.waitForExistence(timeout: 3), "Phromagraph look missing")
        phromagraph.tap()

        // Tone has no duplicated Sky, no Light, no Whites/Blacks, and no unnecessary + More toggle;
        // Sky and local lighting live in the dedicated Mask tool.
        app.buttons["editor.tool.tone"].tap()
        XCTAssertFalse(app.buttons["editor.sub.sky"].exists, "Sky moved into the dedicated Mask tool")
        XCTAssertFalse(app.buttons["editor.sub.light"].exists, "Light tab should be removed")
        XCTAssertFalse(app.buttons["editor.sub.whitesBlacks"].exists, "Whites/Blacks should be removed")
        XCTAssertFalse(app.buttons["editor.advancedToggle"].exists, "Tone has no hidden advanced tabs")
        XCTAssertTrue(app.buttons["editor.tool.mask"].exists, "Mask tool missing")

        // Film category is back with Printer Lights front and center.
        let filmTool = app.buttons["editor.tool.film"]
        XCTAssertTrue(filmTool.waitForExistence(timeout: 3), "Film tool missing on a film look")
        filmTool.tap()
        XCTAssertTrue(app.buttons["editor.sub.printer"].waitForExistence(timeout: 3), "Film has no Printer Lights tab")

        // Color → + More reveals Tinting, and switching to Texture auto-collapses it back.
        app.buttons["editor.tool.color"].tap()
        XCTAssertFalse(app.buttons["editor.sub.tinting"].exists, "Tinting should start collapsed")
        let more = app.buttons["editor.advancedToggle"]
        XCTAssertTrue(more.waitForExistence(timeout: 3), "Color has no + More toggle")
        more.tap()
        XCTAssertTrue(app.buttons["editor.sub.tinting"].waitForExistence(timeout: 3), "+ More didn't reveal Tinting")

        app.buttons["editor.tool.texture"].tap()
        XCTAssertFalse(app.buttons["editor.sub.dehaze"].exists, "Switching panels should auto-collapse + More")
        app.buttons["editor.tool.color"].tap()
        XCTAssertFalse(app.buttons["editor.sub.tinting"].exists, "Returning to Color should stay collapsed")

        app.buttons["editor.save"].tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "✓ didn't close the editor")
    }

    /// Mask tool: create a Radial mask, drag its Exposure slider, switch to Color, enter
    /// Refine (Add/Subtract + Edge Aware), add a Sky mask, and save cleanly.
    func testMaskToolCreateAdjustRefineAndSave() {
        openViewer()
        app.buttons["viewer.edit"].tap()
        let save = app.buttons["editor.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 10)

        let maskTool = app.buttons["editor.tool.mask"]
        XCTAssertTrue(maskTool.waitForExistence(timeout: 3), "Mask tool missing")
        maskTool.tap()

        // Creator strip offers Select (Smart), Depth, Foreground, and gradient/AI masks + Engine sheet.
        XCTAssertTrue(app.buttons["editor.mask.add.select"].waitForExistence(timeout: 3), "Select mask creator missing")
        let engineBtn = app.buttons["editor.mask.engine"]
        XCTAssertTrue(engineBtn.waitForExistence(timeout: 2), "Mask Engine / ML button missing")
        engineBtn.tap()
        XCTAssertTrue(app.navigationBars["Mask Engines & ML"].waitForExistence(timeout: 3), "Mask Engines sheet didn't open")
        XCTAssertTrue(app.segmentedControls["editor.mask.engine.backend"].exists, "Backend picker missing")
        app.buttons["editor.mask.engine.done"].tap()
        let radialBtn = app.buttons["editor.mask.add.radial"]
        XCTAssertTrue(radialBtn.waitForExistence(timeout: 3), "Radial mask creator missing")
        XCTAssertTrue(app.buttons["editor.mask.add.sky"].exists, "Sky mask creator missing")
        XCTAssertTrue(app.buttons["editor.mask.add.depth"].exists, "Depth mask creator missing")
        XCTAssertTrue(app.buttons["editor.mask.add.foreground"].exists, "Foreground mask creator missing")
        if radialBtn.frame.maxX > app.frame.width - 10 {
            app.buttons["editor.mask.add.people"].swipeLeft()
        }
        radialBtn.tap()

        // Active pill and Light sliders (including Black Point) appear.
        XCTAssertTrue(app.buttons["editor.mask.pill.0"].waitForExistence(timeout: 3), "Mask pill didn't appear")
        let exposure = app.descendants(matching: .any).matching(identifier: "editor.slider.maskExposure").firstMatch
        XCTAssertTrue(exposure.waitForExistence(timeout: 3), "Mask Exposure slider missing")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "editor.slider.maskBlackPoint").firstMatch.exists, "Mask Black Point slider missing")
        exposure.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: exposure.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.75)))
        XCTAssertTrue(app.buttons["editor.undo"].isEnabled, "dragging mask exposure made no edit")

        // Switch to Curve tab (per-mask Lightroom Tone Curve).
        app.buttons["editor.mask.group.curve"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "editor.curve.canvas").firstMatch.waitForExistence(timeout: 2), "Per-mask Tone Curve missing")

        // Switch to Color tab.
        app.buttons["editor.mask.group.color"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "editor.slider.maskWarmth").firstMatch.waitForExistence(timeout: 2))

        // Enter Refine mode: Smart (Range + All Similar) and Brush (Edge Aware + Size).
        app.buttons["editor.mask.refine"].tap()
        XCTAssertTrue(app.buttons["editor.mask.refine.done"].waitForExistence(timeout: 3), "Refine mode didn't open")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "editor.slider.maskSmartRange").firstMatch.waitForExistence(timeout: 2), "Smart Range slider missing")
        // Overlay eye button stays anchored in the top-left corner and can toggle off/on.
        let eye = app.buttons["editor.mask.overlayToggle"]
        XCTAssertTrue(eye.waitForExistence(timeout: 2), "Overlay eye toggle missing in Refine mode")
        XCTAssertLessThan(eye.frame.minX, 60, "Eye toggle drifted horizontally in Refine mode: \(eye.frame)")
        XCTAssertLessThan(eye.frame.minY, 260, "Eye toggle drifted vertically in Refine mode: \(eye.frame)")
        eye.tap()
        eye.tap()
        // Switch Refine tool to Box (shows Tighten / Grow slider), then Brush and paint a stroke.
        app.buttons["editor.mask.refine.tool.box"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "editor.slider.maskShapeExpand").firstMatch.waitForExistence(timeout: 2), "Tighten / Grow slider missing")
        XCTAssertTrue(app.buttons["editor.mask.refine.tool.lasso"].exists, "Lasso tool missing")
        app.buttons["editor.mask.refine.tool.brush"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "editor.slider.maskBrushSize").firstMatch.waitForExistence(timeout: 2))
        let canvas = app.descendants(matching: .any).matching(identifier: "editor.canvas").firstMatch
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))
        XCTAssertTrue(app.buttons["editor.mask.refine.clear"].waitForExistence(timeout: 3), "Painting a brush stroke didn't add strokes")
        app.buttons["editor.mask.refine.done"].tap()

        // Add a second mask (Sky), then verify 1-tap Delete removes it and Undo restores it.
        app.buttons["editor.mask.add"].tap()
        let skyBtn = app.buttons["editor.mask.add.sky"]
        XCTAssertTrue(skyBtn.waitForExistence(timeout: 3))
        skyBtn.tap()
        XCTAssertTrue(app.buttons["editor.mask.pill.1"].waitForExistence(timeout: 3), "Second mask pill didn't appear")

        let deleteBtn = app.buttons["editor.mask.delete"]
        XCTAssertTrue(deleteBtn.waitForExistence(timeout: 2), "1-tap mask Delete button missing")
        deleteBtn.tap()
        XCTAssertFalse(app.buttons["editor.mask.pill.1"].waitForExistence(timeout: 1.5), "1-tap Delete didn't remove second mask")
        app.buttons["editor.undo"].tap()
        XCTAssertTrue(app.buttons["editor.mask.pill.1"].waitForExistence(timeout: 2), "Undo didn't restore deleted mask")

        save.tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "✓ didn't close the editor")
    }

    /// Foreground mask: tap Curve, drag a point on the curve canvas so changes stick, open Refine,
    /// adjust Range, and save cleanly.
    func testForegroundMaskCurveAndRefineRange() {
        openViewer()
        app.buttons["viewer.edit"].tap()
        let save = app.buttons["editor.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 10)

        let maskTool = app.buttons["editor.tool.mask"]
        XCTAssertTrue(maskTool.waitForExistence(timeout: 3), "Mask tool missing")
        maskTool.tap()

        let fgBtn = app.buttons["editor.mask.add.foreground"]
        XCTAssertTrue(fgBtn.waitForExistence(timeout: 3), "Foreground mask creator missing")
        if fgBtn.frame.maxX > app.frame.width - 10 {
            app.buttons["editor.mask.add.subject"].swipeLeft()
        }
        fgBtn.tap()

        XCTAssertTrue(app.buttons["editor.mask.pill.0"].waitForExistence(timeout: 3), "Foreground mask pill didn't appear")

        // Tap Curve button and drag a point on the Tone Curve canvas.
        let curveTab = app.buttons["editor.mask.group.curve"]
        XCTAssertTrue(curveTab.waitForExistence(timeout: 3), "Curve tab button missing")
        curveTab.tap()
        let curveCanvas = app.descendants(matching: .any).matching(identifier: "editor.curve.canvas").firstMatch
        XCTAssertTrue(curveCanvas.waitForExistence(timeout: 3), "Per-mask Tone Curve canvas missing for Foreground mask")
        curveCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: curveCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)))
        XCTAssertTrue(app.buttons["editor.undo"].isEnabled, "Dragging Foreground mask Tone Curve made no edit")
        XCTAssertTrue(app.buttons["editor.curve.reset"].waitForExistence(timeout: 2), "Curve change didn't stick on Foreground mask")

        // Open Refine and drag Range slider.
        app.buttons["editor.mask.refine"].tap()
        XCTAssertTrue(app.buttons["editor.mask.refine.done"].waitForExistence(timeout: 3), "Refine mode didn't open for Foreground mask")
        let fgRange = app.descendants(matching: .any).matching(identifier: "editor.slider.maskForegroundRange").firstMatch
        let smartRange = app.descendants(matching: .any).matching(identifier: "editor.slider.maskSmartRange").firstMatch
        let rangeSlider = fgRange.waitForExistence(timeout: 1.5) ? fgRange : smartRange
        XCTAssertTrue(rangeSlider.waitForExistence(timeout: 2), "Range slider missing in Foreground Refine mode")
        rangeSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: rangeSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.75)))
        app.buttons["editor.mask.refine.done"].tap()

        save.tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "✓ didn't close the editor")
    }

    /// Select → ⋯ → Apply Look puts one look on several photos at once.
    func testGridAppliesALookToSeveralPhotos() {
        openViewer()
        app.buttons["viewer.grid"].tap()
        XCTAssertTrue(app.buttons["grid.select"].waitForExistence(timeout: 4))
        app.buttons["grid.select"].tap()
        let cells = app.descendants(matching: .any).matching(identifier: "grid.cell")
        XCTAssertGreaterThanOrEqual(cells.count, 2)
        cells.element(boundBy: 0).tap()
        cells.element(boundBy: 1).tap()
        app.buttons["grid.more"].tap()
        let applyLook = app.buttons["Apply Look…"]   // menu items are found by label
        XCTAssertTrue(applyLook.waitForExistence(timeout: 3), "the ⋯ menu has no Apply Look")
        applyLook.tap()
        let phromagraph = app.buttons["grid.look.phromagraph"]
        XCTAssertTrue(phromagraph.waitForExistence(timeout: 4), "Apply Look doesn't list Phromagraph")
        phromagraph.tap()
        XCTAssertTrue(app.staticTexts["Phromagraph applied to 2"].waitForExistence(timeout: 4), "no confirmation that the look was applied")
    }

    // MARK: Selecting in the grid (like Photos)

    /// How many photos the grid has selected (a -uitest probe).
    private func selectionCount() -> Int {
        let probe = app.staticTexts.matching(identifier: "grid.selection").firstMatch
        guard probe.exists else { return -1 }
        return Int(probe.label) ?? -1
    }

    private func waitForSelection(_ expected: Int, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if selectionCount() == expected { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return selectionCount() == expected
    }

    private func openGrid() -> XCUIElementQuery {
        openViewer()
        app.buttons["viewer.grid"].tap()
        XCTAssertTrue(app.buttons["grid.select"].waitForExistence(timeout: 4), "the grid didn't open")
        let cells = app.descendants(matching: .any).matching(identifier: "grid.cell")
        XCTAssertEqual(cells.count, 3)
        return cells
    }

    /// Holding a photo starts Select mode with it selected; in Select mode a tap toggles a
    /// photo, and holding selects too.
    func testHoldingAPhotoSelectsItAndTapsToggleSelection() {
        let cells = openGrid()
        cells.element(boundBy: 0).press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["grid.cancel"].waitForExistence(timeout: 3), "holding a photo didn't start Select mode")
        XCTAssertTrue(waitForSelection(1), "holding a photo didn't select it (\(selectionCount()))")
        XCTAssertTrue(app.buttons["grid.delete"].exists, "no Select toolbar")
        cells.element(boundBy: 1).tap()
        XCTAssertTrue(waitForSelection(2), "a tap in Select mode didn't select (\(selectionCount()))")
        cells.element(boundBy: 1).tap()
        XCTAssertTrue(waitForSelection(1), "a second tap didn't deselect (\(selectionCount()))")
        cells.element(boundBy: 0).tap()
        XCTAssertTrue(waitForSelection(0), "tapping the held photo didn't deselect it (\(selectionCount()))")
        XCTAssertTrue(app.buttons["grid.cancel"].exists, "deselecting everything left Select mode")
        cells.element(boundBy: 2).press(forDuration: 1.0)
        XCTAssertTrue(waitForSelection(1), "holding in Select mode didn't select (\(selectionCount()))")
        // The toolbar acts on what was selected by holding.
        app.buttons["grid.delete"].tap()
        confirmMoveToTrash()
        XCTAssertTrue(waitForRollCount(2), "trashing the held selection didn't remove it (\(rollCount()))")
    }

    /// Sweeping sideways across photos in Select mode selects the run; so does holding a
    /// photo and dragging before lifting.
    func testSweepingAcrossPhotosSelectsTheRun() {
        let cells = openGrid()
        let first = cells.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let last = cells.element(boundBy: 2).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        app.buttons["grid.select"].tap()
        XCTAssertTrue(app.buttons["grid.cancel"].waitForExistence(timeout: 3))
        first.press(forDuration: 0.05, thenDragTo: last)
        XCTAssertTrue(waitForSelection(3), "a sweep didn't select the run (\(selectionCount()))")
        app.buttons["grid.cancel"].tap()
        XCTAssertTrue(app.buttons["grid.select"].waitForExistence(timeout: 3))
        first.press(forDuration: 1.0, thenDragTo: last)
        XCTAssertTrue(app.buttons["grid.cancel"].waitForExistence(timeout: 3), "hold and drag didn't start Select mode")
        XCTAssertTrue(waitForSelection(3), "hold and drag didn't select the run (\(selectionCount()))")
    }

    func testGridSelectTrashTwoThenRestoreFromTheTrash() {
        openViewer()
        let before = rollCount()
        app.buttons["viewer.grid"].tap()
        XCTAssertTrue(app.buttons["grid.select"].waitForExistence(timeout: 4))
        app.buttons["grid.select"].tap()
        let cells = app.descendants(matching: .any).matching(identifier: "grid.cell")
        XCTAssertGreaterThanOrEqual(cells.count, 2)
        cells.element(boundBy: 0).tap()
        cells.element(boundBy: 1).tap()
        app.buttons["grid.delete"].tap()
        confirmMoveToTrash()
        XCTAssertTrue(waitForRollCount(before - 2), "Batch trash didn't remove both (\(before) → \(rollCount()))")
        app.buttons["grid.trash"].tap()
        let trashed = app.descendants(matching: .any).matching(identifier: "trash.cell")
        XCTAssertTrue(trashed.firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(trashed.count, 2)
        trashed.element(boundBy: 0).tap()
        XCTAssertTrue(waitForRollCount(before - 1), "Restoring from the Trash didn't bring it back")
    }

    // MARK: Crop (like Photos)

    private static let fullCrop = "0.000,0.000,1.000,1.000"

    /// The crop the editor has stored (a -uitest probe: "x,y,w,h").
    private func cropState() -> String {
        let probe = app.staticTexts.matching(identifier: "crop.state").firstMatch
        return probe.exists ? probe.label : "no probe"
    }

    private func waitForCropState(timeout: TimeInterval = 5, _ matches: (String) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let state = cropState()
            if state != "no probe", matches(state) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        let state = cropState()
        return state != "no probe" && matches(state)
    }

    private func openCrop() {
        app.buttons["viewer.edit"].tap()
        let crop = app.buttons["editor.tool.crop"]
        XCTAssertTrue(crop.waitForExistence(timeout: 8), "editor didn't open")
        Thread.sleep(forTimeInterval: 1.5)   // the photo finishes loading
        crop.tap()
        XCTAssertTrue(app.buttons["crop.rotate"].waitForExistence(timeout: 4), "the Crop panel didn't show")
        Thread.sleep(forTimeInterval: 1.2)   // the opening animation
    }

    /// Dragging a corner crops (Photos-style handles over the dimmed photo); Reset, shown
    /// only once something differs from the original, brings back the whole photo.
    func testCropCornerDragAndReset() {
        openViewer()
        openCrop()
        XCTAssertTrue(waitForCropState { $0 == Self.fullCrop }, "a fresh photo isn't uncropped: \(cropState())")
        XCTAssertFalse(app.buttons["crop.reset"].exists, "Reset shows before anything changed")

        let handle = app.descendants(matching: .any).matching(identifier: "crop.handle.topLeft").firstMatch
        let start: XCUICoordinate
        if handle.waitForExistence(timeout: 4) {
            start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        } else {
            // The seeded photo is 4:3, so the box spans the canvas's width less its margins,
            // centred: its top-left corner from the canvas's frame.
            let canvas = app.descendants(matching: .any).matching(identifier: "editor.canvas").firstMatch
            XCTAssertTrue(canvas.exists, "no canvas and no crop handles")
            let f = canvas.frame
            let w = f.width - 52
            start = canvas.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: 26, dy: f.height / 2 - w * 0.75 / 2))
        }
        start.press(forDuration: 0.15, thenDragTo: start.withOffset(CGVector(dx: 70, dy: 60)))
        XCTAssertTrue(waitForCropState { $0 != Self.fullCrop }, "dragging the corner didn't crop: \(cropState())")
        let reset = app.buttons["crop.reset"]
        XCTAssertTrue(reset.waitForExistence(timeout: 3), "no Reset after cropping")
        Thread.sleep(forTimeInterval: 1.2)   // the box springs back to fill the canvas
        XCTAssertEqual(app.state, .runningForeground)
        reset.tap()
        XCTAssertTrue(waitForCropState { $0 == Self.fullCrop }, "Reset didn't bring back the whole photo: \(cropState())")
        // Rotate and flip animate and come back; leaving Crop keeps the editor working.
        app.buttons["crop.rotate"].tap()
        Thread.sleep(forTimeInterval: 1.2)
        app.buttons["crop.flip"].tap()
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertTrue(app.buttons["crop.reset"].waitForExistence(timeout: 3), "a quarter turn didn't count as a change")
        app.buttons["crop.reset"].tap()
        Thread.sleep(forTimeInterval: 1.2)
        app.buttons["editor.tool.looks"].tap()
        XCTAssertTrue(app.buttons["editor.save"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// iOS 17 Photos' zoom-to-crop: zoomed in, a Crop button crops the photo to what's on
    /// screen, stored as its grade (Edit → Crop shows it, with Reset).
    func testZoomedInPhotoCropsToWhatsOnScreen() {
        openViewer()
        let photo = app.descendants(matching: .any).matching(identifier: "viewer.photo").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 6), "the photo page isn't zoomable")
        XCTAssertFalse(app.buttons["viewer.zoomCrop"].exists, "Crop shows at fit")
        photo.pinch(withScale: 3, velocity: 2)
        let crop = app.buttons["viewer.zoomCrop"]
        XCTAssertTrue(crop.waitForExistence(timeout: 4), "no Crop button when zoomed in (\(zoomProbe()))")
        crop.tap()
        XCTAssertTrue(app.staticTexts["Cropped"].waitForExistence(timeout: 4), "zoom-crop didn't confirm")
        XCTAssertTrue(app.buttons["viewer.undo"].exists, "zoom-crop offers no Undo")
        Thread.sleep(forTimeInterval: 1.5)   // the re-render
        openCrop()
        XCTAssertTrue(waitForCropState { $0 != Self.fullCrop }, "the zoom-crop wasn't stored: \(cropState())")
        XCTAssertTrue(app.buttons["crop.reset"].waitForExistence(timeout: 3), "no Reset for the zoom-crop")
    }

    /// A crop is easy to take back from the viewer: the zoom-crop's message has Undo, and
    /// ⋯ → Reset Crop (only there when the photo is cropped) brings back the whole photo,
    /// with Undo too.
    func testCropUndoAndResetFromTheViewer() {
        openViewer()
        let photo = app.descendants(matching: .any).matching(identifier: "viewer.photo").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 6), "the photo page isn't zoomable")
        let more = app.buttons["viewer.more"]
        more.tap()
        XCTAssertTrue(app.buttons["Copy Grade"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Reset Crop"].exists, "Reset Crop shows on an uncropped photo")
        app.buttons["Copy Grade"].tap()   // closes the menu

        // Zoom-crop, then the message's Undo.
        photo.pinch(withScale: 3, velocity: 2)
        let zoomCrop = app.buttons["viewer.zoomCrop"]
        XCTAssertTrue(zoomCrop.waitForExistence(timeout: 4), "no Crop button when zoomed in")
        zoomCrop.tap()
        let undo = app.buttons["viewer.undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 4), "zoom-crop offers no Undo")
        undo.tap()
        Thread.sleep(forTimeInterval: 1.5)   // the re-render
        more.tap()
        XCTAssertTrue(app.buttons["Copy Grade"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Reset Crop"].exists, "Undo didn't take the crop back")
        app.buttons["Copy Grade"].tap()

        // Zoom-crop again and let the message go: ⋯ → Reset Crop.
        photo.pinch(withScale: 3, velocity: 2)
        XCTAssertTrue(zoomCrop.waitForExistence(timeout: 4), "no Crop button the second time")
        zoomCrop.tap()
        XCTAssertTrue(app.staticTexts["Cropped"].waitForExistence(timeout: 4))
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.staticTexts["Cropped"])
        wait(for: [gone], timeout: 6)
        more.tap()
        let reset = app.buttons["Reset Crop"]
        XCTAssertTrue(reset.waitForExistence(timeout: 3), "⋯ has no Reset Crop on a cropped photo")
        reset.tap()
        XCTAssertTrue(app.staticTexts["Crop reset"].waitForExistence(timeout: 4), "Reset Crop didn't confirm")
        XCTAssertTrue(app.buttons["viewer.undo"].exists, "Reset Crop offers no Undo")
        Thread.sleep(forTimeInterval: 1.5)   // the re-render
        openCrop()
        XCTAssertTrue(waitForCropState { $0 == Self.fullCrop }, "Reset Crop didn't bring back the whole photo: \(cropState())")
        XCTAssertFalse(app.buttons["crop.reset"].exists, "the editor still sees a crop after Reset Crop")
    }

    /// Editor header, Film tool, Lightroom-style Tone Curve, and histogram toggle fit cleanly
    /// on screen without overlapping and edit the photo.
    func testEditorToneCurveAndHistogramFitOnScreen() {
        openViewer()
        app.buttons["viewer.edit"].tap()
        XCTAssertTrue(app.buttons["editor.tool.tone"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 1.5)

        // Pick a film look (Phromagraph) and confirm the Film tool appears on the bottom bar.
        let phromagraph = app.buttons["Phromagraph"]
        XCTAssertTrue(phromagraph.waitForExistence(timeout: 3), "Phromagraph look missing")
        phromagraph.tap()
        XCTAssertTrue(app.buttons["editor.tool.film"].waitForExistence(timeout: 3), "Film tool should appear on film looks")

        let screen = app.windows.firstMatch.frame
        let headerIDs = ["editor.cancel", "editor.undo", "editor.histogram.toggle", "editor.more", "editor.save"]
        XCTAssertFalse(app.buttons["editor.export"].exists, "Export button removed from editor header")
        let headerFrames = headerIDs.map { id -> CGRect in
            let el = app.buttons[id]
            XCTAssertTrue(el.waitForExistence(timeout: 3), "header button \(id) missing")
            XCTAssertTrue(screen.contains(el.frame), "header button \(id) off screen: \(el.frame)")
            return el.frame
        }
        for (a, b) in zip(headerFrames, headerFrames.dropFirst()) {
            XCTAssertLessThanOrEqual(a.maxX, b.minX + 1.0, "header buttons overlap: \(a) vs \(b)")
        }

        // Toggle live histogram overlay.
        app.buttons["editor.histogram.toggle"].tap()

        // Open Tone -> Curve and drag to add a point.
        app.buttons["editor.tool.tone"].tap()
        let curveTab = app.buttons["editor.sub.toneCurve"]
        XCTAssertTrue(curveTab.waitForExistence(timeout: 3), "Tone has no Curve tab")
        curveTab.tap()

        for ch in ["rgb", "red", "green", "blue"] {
            let pill = app.buttons["editor.curve.channel.\(ch)"]
            XCTAssertTrue(pill.waitForExistence(timeout: 2), "missing curve channel \(ch)")
            XCTAssertTrue(screen.contains(pill.frame), "curve channel \(ch) off screen")
        }
        let canvas = app.otherElements["editor.curve.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 3), "no curve canvas")
        XCTAssertTrue(screen.contains(canvas.frame), "curve canvas off screen: \(canvas.frame)")

        // Drag on the curve canvas to add & lift a midpoint, then tap that same point to remove it.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)))
        XCTAssertTrue(app.buttons["editor.curve.reset"].waitForExistence(timeout: 3), "dragging curve didn't show Reset")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        let resetGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.buttons["editor.curve.reset"])
        wait(for: [resetGone], timeout: 3)

        // Switch to Parametric 2x2 sliders and confirm all four fit on screen.
        app.buttons["editor.curve.parametric"].tap()
        for id in ["curveHighlights", "curveLights", "curveDarks", "curveShadows"] {
            let s = app.descendants(matching: .any).matching(identifier: "editor.slider.\(id)").firstMatch
            XCTAssertTrue(s.waitForExistence(timeout: 2), "missing parametric slider \(id)")
            XCTAssertTrue(screen.contains(s.frame), "parametric slider \(id) clipped/off screen: \(s.frame)")
        }

        // Save and close.
        app.buttons["editor.save"].tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "Save didn't return to viewer")
    }
}

/// Grants the app full Photos access the way a person would, so the Photos integration unit
/// tests (which run after the UI tests) can use the library. Export is the only part of the
/// app that touches Photos now.
final class PhotosAccessTests: XCTestCase {
    func testGrantPhotosAccess() throws {
        let app = XCUIApplication()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = ["-uitest", "-uitest-photos", "1"]
        app.launch()
        let seeded = app.staticTexts["roll.seeded"]
        let until = Date().addingTimeInterval(40)
        while !seeded.exists && Date() < until {
            for source in [springboard.alerts, app.alerts] {
                let alert = source.firstMatch
                guard alert.exists else { continue }
                for label in ["Allow Full Access", "Allow Access to All Photos", "Allow"] where alert.buttons[label].exists {
                    alert.buttons[label].tap()
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(seeded.exists, "the app never finished asking for Photos access")
    }
}
