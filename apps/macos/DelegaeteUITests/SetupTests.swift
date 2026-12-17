import XCTest

final class SetupTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchRequiresConsentAndSharingIsOptIn() {
        let app = XCUIApplication()
        app.launchArguments.append("--ui-testing")
        app.launch()
        let start = app.buttons["Start Session"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        XCTAssertFalse(start.isEnabled)

        app.buttons["Pair a Phone"].click()
        XCTAssertTrue(app.buttons["Start Sharing"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Stop Sharing"].exists)
        XCTAssertFalse(app.buttons["Approve Matching Code"].exists)
        app.buttons["Done"].click()
        XCTAssertFalse(app.buttons["Start Sharing"].exists)
    }
}
