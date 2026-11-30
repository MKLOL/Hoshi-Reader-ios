import XCTest

final class PrivateLibraryNavigationUITests: XCTestCase {
    @MainActor func testReaderSettingsAndPrivateAccessWithoutToken() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_URL"] = "http://localhost"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_TOKEN"] = ""
        app.launch()

        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.buttons["News"].exists)
        XCTAssertFalse(app.tabBars.buttons["Podcasts"].exists)
        settings.tap()
        XCTAssertTrue(app.buttons["Reader tutorial"].exists)
        XCTAssertFalse(app.buttons["Private library"].exists)
        app.buttons["About"].tap()
        app.staticTexts["Version"].press(forDuration: 1)
        app.buttons["Private library"].tap()
        XCTAssertTrue(app.secureTextFields["Library token"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["Base URL"].exists)
        XCTAssertFalse(app.buttons["Sync now"].exists)
    }
}
