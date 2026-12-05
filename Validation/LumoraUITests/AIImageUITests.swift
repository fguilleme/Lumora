import XCTest

final class AIImageUITests: XCTestCase {
    /// Loopback test double; checks the actual session/history/persistence path.
    @MainActor func testApplyResultToCurrentPhotoSupportsUndoAndRelaunch() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "AI",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-ai.provider", "custom", "-ai.customURL", "http://localhost:8765/v1/images/edits",
                               "-ai.customModel", "fixture-model"]
        app.launch()
        let instruction = "Apply a test edit to the current photo."
        let prompt = app.textFields["ai-prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 30))
        prompt.tap(); prompt.typeText(instruction)
        app.buttons["Done"].tap()
        app.buttons["ai-generate"].tap()
        confirmLocalSend(in: app)
        XCTAssertTrue(app.buttons["ai-save-copy"].waitForExistence(timeout: 20))
        app.buttons["Current photo"].tap()
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "AI result destination"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(app.buttons["ai-apply-edit"].exists)
        app.buttons["ai-apply-edit"].tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 20))
        let tab = app.buttons["editor-tab-AI"]
        XCTAssertEqual(tab.value as? String, "Adjustments applied")
        XCTAssertTrue(app.buttons["ai-used-instruction"].exists)
        app.buttons["Undo"].tap()
        XCTAssertEqual(tab.value as? String, "No adjustments")
        XCTAssertFalse(app.buttons["ai-used-instruction"].exists)
        app.buttons["Redo"].tap()
        XCTAssertEqual(tab.value as? String, "Adjustments applied")
        XCTAssertTrue(app.buttons["ai-used-instruction"].exists)
        app.terminate()
        // Restore the same isolated library rather than reimporting the fixture.
        app.launchArguments = ["--app-store-library", "--app-store-panel", "AI",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 30))
        XCTAssertEqual(tab.value as? String, "Adjustments applied")
        XCTAssertTrue(app.descendants(matching: .any)["photo-canvas"].exists)
        assertUsedInstruction(in: app, equals: instruction)
        XCTAssertTrue(app.staticTexts["ai-used-model"].label.contains("fixture-model"))
    }

    @MainActor func testPortraitKeyboardKeepsFullWidthControls() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "AI",
                               "-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR", "-ai.provider", "openAI"]
        app.launch()
        let prompt = app.textFields["ai-prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 30))
        let canvas = app.descendants(matching: .any)["photo-canvas"]
        let initialHeight = canvas.frame.height
        prompt.tap(); prompt.typeText("Colorier la photo")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let generate = app.buttons["ai-generate"]
        XCTAssertGreaterThan(canvas.frame.width, app.frame.width * 0.9)
        XCTAssertGreaterThan(prompt.frame.width, app.frame.width * 0.8)
        XCTAssertGreaterThanOrEqual(prompt.frame.minY, app.buttons["ai-settings"].frame.maxY - 2)
        XCTAssertGreaterThanOrEqual(generate.frame.minY, prompt.frame.maxY - 2)
        XCTAssertLessThan(generate.frame.height, 65)
        XCTAssertTrue(generate.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "AI portrait keyboard fixed"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["Terminé"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertGreaterThan(canvas.frame.height, initialHeight - 2)
        app.terminate()
    }

    @MainActor func testLandscapeAndControlsSideRemainAvailable() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        for side in ["leading", "trailing"] {
            app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "AI",
                                   "-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR",
                                   "-ai.provider", "openAI", "-editor.controlsSide", side]
            app.launch()
            let prompt = app.textFields["ai-prompt"]
            XCTAssertTrue(prompt.waitForExistence(timeout: 30))
            let canvas = app.descendants(matching: .any)["photo-canvas"]
            XCTAssertLessThan(canvas.frame.width, app.frame.width * 0.7)
            if side == "leading" { XCTAssertLessThan(prompt.frame.midX, canvas.frame.midX) }
            else { XCTAssertGreaterThan(prompt.frame.midX, canvas.frame.midX) }
            XCTAssertTrue(prompt.isHittable)
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "AI landscape \(side)"; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
    }

    @MainActor func testPersonalKeyCanBeSavedAndRemoved() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "AI",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-ai.provider", "custom"]
        func openSettings() {
            XCTAssertTrue(app.buttons["ai-settings"].waitForExistence(timeout: 30))
            app.buttons["ai-settings"].tap()
            XCTAssertTrue(app.navigationBars["AI settings"].waitForExistence(timeout: 5))
        }
        app.launch(); openSettings()
        // This simulator's custom provider has no key; never overwrite another saved key.
        XCTAssertFalse(app.buttons["ai-remove-key"].exists)
        let field = app.secureTextFields["ai-api-key"]
        field.tap(); field.typeText("lumora-simulator-validation-key")
        app.buttons["ai-save-key"].tap()
        XCTAssertTrue(app.buttons["ai-remove-key"].waitForExistence(timeout: 5))
        app.terminate(); app.launch(); openSettings()
        XCTAssertTrue(app.buttons["ai-remove-key"].exists)
        app.buttons["ai-remove-key"].tap()
        XCTAssertTrue(app.buttons["ai-remove-key"].waitForNonExistence(timeout: 5))
    }

    /// Requires Validation/AI/mock_image_server.py on loopback. Never uses API credits.
    @MainActor func testCustomServerPreviewAndSaveCopy() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "AI",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-ai.provider", "custom", "-ai.customURL", "http://localhost:8765/v1/images/edits"]
        app.launch()
        let instruction = "Make an arbitrary edit; this is a loopback test, not a real AI image."
        let prompt = app.textFields["ai-prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 30))
        prompt.tap(); prompt.typeText(instruction)
        app.buttons["Done"].tap()
        app.buttons["ai-generate"].tap()
        let alert = app.alerts["Send photo and instruction?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["ai-generate"].isEnabled)
        XCTAssertFalse(app.buttons["ai-save-copy"].waitForExistence(timeout: 2))
        app.buttons["ai-generate"].tap()
        confirmLocalSend(in: app)
        let appeared = app.buttons["ai-save-copy"].waitForExistence(timeout: 15)
        if !appeared {
            let failure = XCTAttachment(screenshot: app.screenshot()); failure.name = "AI local request failure"; failure.lifetime = .keepAlways; add(failure)
        }
        XCTAssertTrue(appeared, app.debugDescription)
        app.buttons["Before"].tap()
        app.buttons["AI result"].tap()
        app.buttons["ai-save-copy"].tap()
        XCTAssertTrue(app.textFields["ai-prompt"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["ai-review"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["photo-canvas"].exists)
        app.terminate()
        app.launchArguments = ["--app-store-library", "--app-store-panel", "AI",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        assertUsedInstruction(in: app, equals: instruction)
    }

    @MainActor private func assertUsedInstruction(in app: XCUIApplication, equals instruction: String) {
        let disclosure = app.buttons["ai-used-instruction"]
        XCTAssertTrue(disclosure.waitForExistence(timeout: 30))
        disclosure.tap()
        let used = app.staticTexts["ai-used-prompt"]
        XCTAssertTrue(used.waitForExistence(timeout: 5))
        XCTAssertEqual(used.label, instruction)
    }

    @MainActor private func confirmLocalSend(in app: XCUIApplication) {
        let alert = app.alerts["Send photo and instruction?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@",
            "http://localhost:8765/v1/images/edits")).firstMatch.exists)
        alert.buttons["Send to localhost"].tap()
    }

    @MainActor func testConnectionsAndReusableInstructions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--app-store-image", "DetailFeedback.jpg", "--app-store-panel", "AI",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let settings = app.buttons["ai-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 30))
        settings.tap()
        XCTAssertTrue(app.navigationBars["AI settings"].waitForExistence(timeout: 5))
        let provider = app.buttons["ai-provider"]
        XCTAssertTrue(provider.exists)
        provider.tap(); app.buttons["fal.ai"].tap()
        XCTAssertTrue(app.links["ai-fal-keys-link"].exists || app.buttons["ai-fal-keys-link"].exists)
        XCTAssertEqual(app.textFields["ai-fal-model"].value as? String, "blackforestlabs/flux-3/edit-image")
        let falShot = XCTAttachment(screenshot: app.screenshot()); falShot.name = "AI fal settings"; falShot.lifetime = .keepAlways; add(falShot)
        provider.tap(); app.buttons["Custom server"].tap()
        XCTAssertTrue(app.textFields["ai-custom-url"].exists)
        provider.tap(); app.buttons["OpenAI"].tap()
        XCTAssertTrue(app.links["ai-openai-keys-link"].exists || app.buttons["ai-openai-keys-link"].exists)
        app.navigationBars["AI settings"].buttons["Done"].tap()
        let prompt = app.textFields["ai-prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.tap(); prompt.typeText("Remove the cables while preserving the rest of the photo.")
        app.buttons["ai-save-prompt"].tap()
        let alert = app.alerts["Save instruction"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Save"].tap()
        app.buttons["ai-saved-prompts"].tap()
        XCTAssertTrue(app.navigationBars["Saved instructions"].waitForExistence(timeout: 5))
        let saved = app.buttons.containing(.staticText, identifier: "Remove the cables while preserving the rest of the photo.").firstMatch
        XCTAssertTrue(saved.exists)
        let savedShot = XCTAttachment(screenshot: app.screenshot()); savedShot.name = "AI saved instructions"; savedShot.lifetime = .keepAlways; add(savedShot)
        saved.tap()
        XCTAssertEqual(prompt.value as? String, "Remove the cables while preserving the rest of the photo.")
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["ai-saved-prompts"].waitForExistence(timeout: 30))
        app.buttons["ai-saved-prompts"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        saved.swipeLeft(); app.buttons["Delete"].tap()
        app.navigationBars["Saved instructions"].buttons["Done"].tap()
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "AI editor"; shot.lifetime = .keepAlways; add(shot)
    }
}
