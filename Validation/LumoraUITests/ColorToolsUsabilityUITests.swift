import XCTest

final class ColorToolsUsabilityUITests: XCTestCase {
    @MainActor private func launch(_ language: String = "en") -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "Color Tools",
                               "-AppleLanguages", "(\(language))"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["mixer-color-menu"].firstMatch.waitForExistence(timeout: 30))
        return app
    }
    @MainActor private func capture(_ name: String, app: XCUIApplication) {
        // Capture the settled presentation, including sheet and rotation animations.
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    @MainActor func testMixerAreasAndGradingColorWithUndo() {
        let app = launch()
        let undo = app.buttons["arrow.uturn.backward"]
        XCTAssertFalse(undo.isEnabled)
        app.buttons["mixer-show-areas"].tap()
        let areaTitle = app.staticTexts["mixer-areas-title"]
        XCTAssertTrue(areaTitle.waitForExistence(timeout: 30))
        app.descendants(matching: .any)["mixer-color-menu"].firstMatch.tap()
        app.descendants(matching: .any)["mixer-band-blue"].firstMatch.tap()
        let blueAreas = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS[c] 'Bl'"), object: areaTitle)
        XCTAssertEqual(XCTWaiter.wait(for: [blueAreas], timeout: 10), .completed)
        XCTAssertFalse(undo.isEnabled)
        capture("Mixer affected areas", app: app)
        app.buttons["color-tools-mode-grading"].tap()
        XCTAssertTrue(areaTitle.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["grading-color-picker"].isHittable)
        XCTAssertTrue(app.buttons["adjustment-value-entry"].isHittable)
        app.buttons["grading-color-picker"].tap()
        let wheel = app.descendants(matching: .any)["grading-wheel"].firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(wheel.frame.width, 260)
        let before = wheel.value as? String
        wheel.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: wheel.coordinate(withNormalizedOffset: .init(dx: 0.8, dy: 0.3)))
        XCTAssertNotEqual(wheel.value as? String, before)
        capture("Grading current color in wheel", app: app)
        app.buttons["grading-wheel-done"].tap()
        let intensity = app.buttons["parameter-saturation"]
        let value = intensity.value as? String
        XCTAssertNotEqual(value, "0")
        undo.tap()
        XCTAssertEqual(intensity.value as? String, "0")
        app.buttons["arrow.uturn.forward"].tap()
        XCTAssertEqual(intensity.value as? String, value)
        app.buttons["color-tools-mode-mixer"].tap()
        XCTAssertTrue(["Blue", "Bleu"].contains(app.descendants(matching: .any)["mixer-color-menu"].firstMatch.value as? String ?? ""))
        XCTAssertFalse(app.buttons["mixer-show-areas"].isSelected)
    }
    @MainActor func testFrenchLayoutAndLandscapeControlsOnBothSides() {
        let app = launch("fr")
        capture("Colorimetrie melangeur", app: app)
        app.buttons["color-tools-mode-grading"].tap()
        XCTAssertTrue(app.staticTexts["color-tools-purpose"].label.contains("teinte"))
        XCTAssertTrue(app.buttons["adjustment-value-entry"].isHittable)
        capture("Colorimetrie coloration", app: app)
        app.descendants(matching: .any)["grading-presets-menu"].firstMatch.tap()
        app.buttons["Portrait chaud"].tap()
        app.buttons["grading-color-picker"].tap()
        let wheel = app.descendants(matching: .any)["grading-wheel"].firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        capture("Colorimetrie couleur actuelle", app: app)
        app.buttons["grading-wheel-done"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        let deadline = Date().addingTimeInterval(5)
        while app.frame.width <= app.frame.height && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(app.buttons["grading-color-picker"].waitForExistence(timeout: 5))
        let before = app.buttons["grading-color-picker"].frame.midX
        capture("Colorimetrie paysage gauche", app: app)
        app.buttons["controls-side-switch"].tap()
        let after = app.buttons["grading-color-picker"].frame.midX
        XCTAssertGreaterThan(abs(after-before), 200)
        XCTAssertTrue(app.buttons["adjustment-value-entry"].isHittable)
        capture("Colorimetrie paysage droite", app: app)
        app.buttons["grading-color-picker"].tap()
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        XCTAssertTrue(wheel.isHittable)
        XCTAssertLessThan(wheel.frame.maxY, app.frame.maxY - 10)
        capture("Colorimetrie roue en paysage", app: app)
        app.buttons["grading-wheel-done"].tap()
        app.buttons["controls-side-switch"].tap()
        XCUIDevice.shared.orientation = .portrait
    }
}
