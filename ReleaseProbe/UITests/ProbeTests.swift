import XCTest
final class ProbeTests: XCTestCase {
    func testReleaseReplay() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["iOS Ready"].waitForExistence(timeout: 10))
        sleep(3)
        app.buttons["Advance"].tap()
        XCTAssertTrue(app.staticTexts["iOS Advanced"].exists)
        sleep(4)
        app.buttons["Finish"].tap()
        XCTAssertTrue(app.staticTexts["iOS Completed"].exists)
        sleep(15)
        XCUIDevice.shared.press(.home)
        sleep(3)
    }
}
