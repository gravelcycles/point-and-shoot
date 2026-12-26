import XCTest

/// Exercises the upgraded Color Mixer:
/// - Bands mode with all 3 H/S/L colour-gradient sliders visible together
/// - Photo Eyedropper in Bands and Wheel modes
/// - Interactive Colour Wheel + custom points + Range
/// - Isolate ("Show affected colours") toggle
/// - Double-tap Mixer pill reset + Undo
final class ColorMixerUITests: XCTestCase {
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

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func openMixer() {
        app.buttons["camera.thumbnail"].tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "viewer didn't open")
        app.buttons["viewer.edit"].tap()
        let save = app.buttons["editor.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8), "editor didn't open")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 10)

        app.buttons["editor.tool.color"].tap()
        let mixerPill = app.buttons["editor.sub.mixer"]
        XCTAssertTrue(mixerPill.waitForExistence(timeout: 3), "Color has no Mixer sub-tab")
        mixerPill.tap()
        XCTAssertTrue(app.buttons["editor.mixer.eyedropper"].waitForExistence(timeout: 3), "Mixer toolbar missing")
    }

    func testBandsWheelEyedropperIsolateAndReset() {
        openMixer()

        // 1. Bands mode shows all 3 H/S/L sliders at once (Red = mix0, mix1, mix2).
        let hue = element("editor.slider.mix0")
        let sat = element("editor.slider.mix1")
        let lum = element("editor.slider.mix2")
        XCTAssertTrue(hue.waitForExistence(timeout: 3), "Red Hue slider missing")
        XCTAssertTrue(sat.exists, "Red Saturation slider missing")
        XCTAssertTrue(lum.exists, "Red Luminance slider missing")

        // Drag Hue and Luminance on Red.
        hue.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.05, thenDragTo: hue.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)))
        lum.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.05, thenDragTo: lum.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
        XCTAssertTrue(app.buttons["editor.undo"].isEnabled, "dragging mixer sliders made no edit")
        attach("mixer-bands")

        // 2. Isolate preview shows chip on the canvas and toggles off cleanly.
        let isolate = app.buttons["editor.mixer.isolate"]
        XCTAssertTrue(isolate.isHittable)
        isolate.tap()
        let chip = app.buttons["editor.mixer.isolateChip"].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 3), "Isolate preview chip didn't appear")
        attach("mixer-isolate")
        chip.tap()
        XCTAssertFalse(chip.waitForExistence(timeout: 1), "Tapping Isolate chip didn't dismiss it")

        // 3. Eyedropper in Bands mode arms, shows hint, and picks a colour on the photo.
        let dropper = app.buttons["editor.mixer.eyedropper"]
        dropper.tap()
        XCTAssertTrue(element("editor.mixer.pickHint").waitForExistence(timeout: 3), "Eyedropper hint missing")
        attach("mixer-eyedropper-armed")
        let canvas = element("editor.canvas")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let deadline = Date().addingTimeInterval(3)
        while element("editor.mixer.pickHint").exists && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTAssertFalse(element("editor.mixer.pickHint").exists, "Eyedropper didn't disarm after picking")

        // 4. Switch to Wheel mode: tap wheel to create a custom point and adjust sliders.
        app.buttons["editor.mixer.mode.wheel"].tap()
        let wheel = element("editor.mixer.wheel")
        XCTAssertTrue(wheel.waitForExistence(timeout: 3), "Colour wheel missing")
        wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.35)).tap()
        XCTAssertTrue(app.buttons["editor.mixer.point.0"].waitForExistence(timeout: 3), "Tapping wheel didn't create a colour point")

        let ptHue = element("editor.slider.pointHue")
        let ptRange = element("editor.slider.pointRange")
        XCTAssertTrue(ptHue.exists && ptRange.exists, "Wheel mode sliders missing")
        ptHue.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.05, thenDragTo: ptHue.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.7)))
        ptRange.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.05, thenDragTo: ptRange.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
        attach("mixer-wheel")

        // 5. Eyedropper in Wheel mode picks a second colour straight from the photo.
        dropper.tap()
        XCTAssertTrue(element("editor.mixer.pickHint").waitForExistence(timeout: 3))
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.55)))
        XCTAssertTrue(app.buttons["editor.mixer.point.1"].waitForExistence(timeout: 4), "Picking on photo didn't add a second custom colour point")
        attach("mixer-wheel-picked")

        // 6. Double-tapping the Mixer pill resets both band and custom point edits cleanly.
        app.buttons["editor.sub.mixer"].doubleTap()
        let cleared = NSPredicate { _, _ in !self.app.buttons["editor.mixer.point.0"].exists }
        expectation(for: cleared, evaluatedWith: nil)
        waitForExpectations(timeout: 3)

        // Undo brings the custom points back.
        app.buttons["editor.undo"].tap()
        XCTAssertTrue(app.buttons["editor.mixer.point.0"].waitForExistence(timeout: 3), "Undo didn't restore custom colour points")
    }
}
