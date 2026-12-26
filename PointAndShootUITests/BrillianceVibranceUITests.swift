import XCTest

/// Verifies Brilliance (Tone) and Vibrance (Color) pills, slider drags, double-tap pill reset, and Undo.
final class BrillianceVibranceUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["-uitest", "-uitest-seed", "2"]
        app.launch()
        XCTAssertTrue(app.buttons["strip.ev"].waitForExistence(timeout: 15), "camera UI didn't appear")
        XCTAssertTrue(app.staticTexts["roll.seeded"].waitForExistence(timeout: 30), "library wasn't seeded")
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    func testBrillianceAndVibranceControlsEditResetAndUndo() {
        app.buttons["camera.thumbnail"].tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 6), "viewer didn't open")
        app.buttons["viewer.edit"].tap()
        let save = app.buttons["editor.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8), "editor didn't open")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 10)

        // 1. Tone → Brilliance
        app.buttons["editor.tool.tone"].tap()
        let brilliancePill = app.buttons["editor.sub.brilliance"]
        XCTAssertTrue(brilliancePill.waitForExistence(timeout: 3), "Tone has no Brilliance sub-tab")
        brilliancePill.tap()
        let brillianceSlider = element("editor.slider.brilliance")
        XCTAssertTrue(brillianceSlider.waitForExistence(timeout: 3), "Brilliance slider missing")
        let defaultBrilliance = brillianceSlider.value as? String
        brillianceSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.05, thenDragTo: brillianceSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.7)))
        XCTAssertNotEqual(brillianceSlider.value as? String, defaultBrilliance, "Dragging Brilliance made no edit")
        XCTAssertTrue(app.buttons["editor.undo"].isEnabled)

        // Double-tap Brilliance pill resets it back to 0.
        brilliancePill.doubleTap()
        XCTAssertEqual(brillianceSlider.value as? String, defaultBrilliance, "Double-tap Brilliance pill didn't reset")
        app.buttons["editor.undo"].tap()
        XCTAssertNotEqual(brillianceSlider.value as? String, defaultBrilliance, "Undo didn't restore Brilliance")

        // 2. Color → Vibrance
        app.buttons["editor.tool.color"].tap()
        let vibrancePill = app.buttons["editor.sub.vibrance"]
        XCTAssertTrue(vibrancePill.waitForExistence(timeout: 3), "Color has no Vibrance sub-tab")
        vibrancePill.tap()
        let vibranceSlider = element("editor.slider.vibrance")
        XCTAssertTrue(vibranceSlider.waitForExistence(timeout: 3), "Vibrance slider missing")
        let defaultVibrance = vibranceSlider.value as? String
        vibranceSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.05, thenDragTo: vibranceSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.7)))
        XCTAssertNotEqual(vibranceSlider.value as? String, defaultVibrance, "Dragging Vibrance made no edit")

        // Double-tap Vibrance pill resets it cleanly.
        vibrancePill.doubleTap()
        XCTAssertEqual(vibranceSlider.value as? String, defaultVibrance, "Double-tap Vibrance pill didn't reset")
    }
}
