import XCTest

final class CreativeFeedbackUITests: XCTestCase {
    @MainActor private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    @MainActor private func open(_ name: String, app: XCUIApplication) {
        let toolbar = app.scrollViews["tools-toolbar"]
        let target = app.buttons["editor-tab-\(name)"]
        func selectIfVisible() -> Bool {
            guard target.exists, target.isHittable,
                  target.frame.intersection(toolbar.frame).width >= target.frame.width-2 else { return false }
            if !target.isSelected { target.tap() }
            return true
        }
        for _ in 0..<12 {
            if selectIfVisible() { return }
            toolbar.swipeLeft()
        }
        for _ in 0..<12 {
            if selectIfVisible() { return }
            toolbar.swipeRight()
        }
        XCTFail("Tab unavailable: \(name)")
    }

    @MainActor func testPresetAmountWithLongPressAndNumericEntry() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "Light",
                               "--app-store-1.3", "-AppleLanguages", "(en)"]
        app.launch()
        XCTAssertTrue(app.buttons["parameter-exposure"].waitForExistence(timeout: 30))
        open("Presets", app: app)
        app.buttons["preset-create"].tap()
        let name = "Amount UI \(UUID().uuidString.prefix(6))"
        let field = app.textFields["preset-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        app.buttons["preset-save"].tap()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 5))
        open("Light", app: app)
        app.buttons["adjustment-reset"].tap()
        open("Presets", app: app)
        let row = app.staticTexts[name]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let apply = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'preset-apply-'")).firstMatch
        apply.tap()
        apply.press(forDuration: 0.7)
        let amount = app.buttons["adjustment-value-entry"]
        XCTAssertTrue(amount.waitForExistence(timeout: 5))
        amount.tap()
        let entry = app.textFields.firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        entry.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "50")
        app.buttons["adjustment-entry-apply"].firstMatch.tap()
        XCTAssertEqual(amount.value as? String, "50 %")
        capture("Preset amount 50 percent", app: app)
        app.buttons["Undo"].tap()
        XCTAssertEqual(amount.value as? String, "100 %")
        app.buttons["Redo"].tap()
        XCTAssertEqual(amount.value as? String, "50 %")
        app.terminate()
        app.launchArguments = ["--app-store-library", "--app-store-panel", "Presets",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 30))
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'preset-apply-'")).firstMatch.press(forDuration: 0.7)
        XCTAssertTrue(amount.waitForExistence(timeout: 5))
        XCTAssertEqual(amount.value as? String, "50 %")
        amount.tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        entry.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "0")
        app.buttons["adjustment-entry-apply"].firstMatch.tap()
        XCTAssertEqual(amount.value as? String, "0 %")
        capture("Preset amount original baseline after relaunch", app: app)
        open("Light", app: app)
        let exposure = app.buttons["parameter-exposure"]
        XCTAssertTrue(exposure.waitForExistence(timeout: 5))
        XCTAssertEqual((exposure.value as? String)?.replacingOccurrences(of: ",", with: "."), "0.00 EV")
    }

    @MainActor func testEraserWorksWithoutAFaceAndUndoRemovesIt() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "EraserFixture.png", "--app-store-panel", "Smart Eraser",
                               "-AppleLanguages", "(en)"]
        app.launch()
        let toggle = app.buttons["manual-healing-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 30))
        useEraserBrush(in: app)
        let undo = app.buttons["eraser-undo"]
        XCTAssertFalse(undo.isEnabled)
        toggle.tap()
        let canvas = app.descendants(matching: .any)["photo-canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        // Wait for the analysis task rather than selecting a face or skin region.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Ready'"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        app.buttons["adjustment-value-entry"].tap()
        let sizeEntry = app.textFields.firstMatch
        XCTAssertTrue(sizeEntry.waitForExistence(timeout: 5))
        sizeEntry.tap()
        sizeEntry.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "12")
        app.buttons["adjustment-entry-apply"].firstMatch.tap()
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let target = app.descendants(matching: .any)["healing-target-handle"].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["No face detected"].exists)
        XCTAssertTrue(app.staticTexts["Local source"].exists)
        XCTAssertTrue(app.buttons["parameter-healing-exposure"].exists)
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        XCTAssertTrue(target.waitForNonExistence(timeout: 5))
        XCTAssertFalse(undo.isEnabled)
        XCTAssertTrue(app.buttons["Redo"].isEnabled)
    }

    @MainActor func testOfflineReconstructionDownloadAndUndo() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "EraserFixture.png", "--app-store-panel", "Smart Eraser",
                               "-AppleLanguages", "(en)"]
        app.launch()
        let toggle = app.buttons["manual-healing-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 30))
        useEraserBrush(in: app)
        installEraserModelIfNeeded(in: app)
        toggle.tap()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Ready'"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        app.buttons["adjustment-value-entry"].tap()
        let entry = app.textFields.firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        entry.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "44")
        app.buttons["adjustment-entry-apply"].firstMatch.tap()
        let canvas = app.descendants(matching: .any)["photo-canvas"].firstMatch
        canvas.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["Offline reconstruction"].waitForExistence(timeout: 60))
        XCTAssertEqual(app.buttons["parameter-healing-size"].value as? String, "44 pt")
        capture("Offline smart eraser", app: app)
        let target = app.descendants(matching: .any)["healing-target-handle"].firstMatch
        XCTAssertTrue(target.exists)
        app.buttons["Undo"].tap()
        XCTAssertTrue(target.waitForNonExistence(timeout: 5))
        canvas.pinch(withScale: 1.5, velocity: 1)
        canvas.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(target.waitForExistence(timeout: 60))
        XCTAssertEqual(app.buttons["parameter-healing-size"].value as? String, "44 pt")
        capture("Finger size eraser after zoom", app: app)
        app.buttons["Undo"].tap()
        XCTAssertTrue(target.waitForNonExistence(timeout: 5))
    }

    @MainActor private func useEraserBrush(in app: XCUIApplication) {
        let mode = app.segmentedControls["eraser-mode"]
        if mode.exists { mode.buttons["Brush"].tap() }
    }

    @MainActor private func installEraserModelIfNeeded(in app: XCUIApplication) {
        let download = app.buttons["eraser-download-model"]
        guard download.exists else { return }
        download.tap()
        let cancel = app.buttons["eraser-cancel-model-download"]
        let preparing = app.descendants(matching: .any)["eraser-model-preparing"].firstMatch
        let installed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !download.exists && !cancel.exists && !preparing.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [installed], timeout: 150), .completed)
    }

    @MainActor func testEraserObjectModeDefaultsToObjectAndKeepsBrushControls() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Object mode requires iOS 27.") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "EraserFixture.png", "--app-store-panel", "Smart Eraser",
                               "-AppleLanguages", "(en)"]
        app.launch()
        let mode = app.segmentedControls["eraser-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 30))
        XCTAssertTrue(mode.buttons["Object"].isSelected)
        XCTAssertFalse(app.switches["eraser-remove-shadow"].exists)
        XCTAssertTrue(app.buttons["eraser-undo"].exists)
        app.buttons["manual-healing-toggle"].tap()
        XCTAssertTrue(app.staticTexts["Tap the object you want to remove."].exists)
        XCTAssertFalse(app.buttons["adjustment-value-entry"].exists)
        useEraserBrush(in: app)
        XCTAssertTrue(mode.buttons["Brush"].isSelected)
        XCTAssertTrue(app.buttons["eraser-undo"].exists)
        XCTAssertTrue(app.buttons["adjustment-value-entry"].waitForExistence(timeout: 10))
    }

    @MainActor func testEraserReconstructsTheObjectSelectedByVision() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Vision segmentation requires a physical device for this fixture.")
        #else
        guard #available(iOS 27, *) else { throw XCTSkip("Object mode requires iOS 27.") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "Smart Eraser",
                               "-AppleLanguages", "(en)"]
        app.launch()
        let toggle = app.buttons["manual-healing-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 30))
        installEraserModelIfNeeded(in: app)
        toggle.tap()
        let canvas = app.descendants(matching: .any)["photo-canvas"].firstMatch
        canvas.coordinate(withNormalizedOffset: .init(dx: 0.49, dy: 0.45)).tap()
        let target = app.descendants(matching: .any)["healing-target-handle"].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 60))
        XCTAssertTrue(app.staticTexts["Offline reconstruction"].exists)
        XCTAssertTrue(app.buttons["parameter-healing-exposure"].exists)
        let editMask = app.buttons["healing-zone-mode"]
        XCTAssertTrue(editMask.exists)
        editMask.tap()
        XCTAssertTrue(app.staticTexts["Paint over any remaining shadow or object detail with Add. Use Erase to protect part of the background."].exists)
        editMask.tap()
        app.buttons["eraser-undo"].tap()
        XCTAssertTrue(target.waitForNonExistence(timeout: 5))
        app.buttons["Redo"].tap()
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        #endif
    }
}
