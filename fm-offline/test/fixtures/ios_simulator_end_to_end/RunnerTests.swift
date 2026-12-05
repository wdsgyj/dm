import XCTest

final class RunnerTests: XCTestCase {
  private func capture(_ app: XCUIApplication, _ name: String) {
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testCounterLifecycle() {
    continueAfterFailure = false
    let app = XCUIApplication(bundleIdentifier: "com.example.fmIosAcceptance")
    app.launch()
    XCTAssertTrue(app.staticTexts["0"].waitForExistence(timeout: 30))
    capture(app, "counter-before")

    let increment = app.buttons["Increment"]
    XCTAssertTrue(increment.waitForExistence(timeout: 10), app.debugDescription)
    increment.tap()
    XCTAssertTrue(app.staticTexts["1"].waitForExistence(timeout: 10))
    capture(app, "counter-after")
    print("FM_IOS_E2E_COUNTER_0_TO_1")

    XCUIDevice.shared.press(.home)
    app.activate()
    XCTAssertTrue(app.staticTexts["1"].waitForExistence(timeout: 10))
    capture(app, "counter-resumed")
    print("FM_IOS_E2E_BACKGROUND_RESUME")

    app.terminate()
    app.launch()
    XCTAssertTrue(app.staticTexts["0"].waitForExistence(timeout: 30))
    capture(app, "counter-restarted")
    print("FM_IOS_E2E_PROCESS_RESTART")
  }
}
