import XCTest

final class ReviewTests: XCTestCase {
  @MainActor func testBackground() throws {
    let app = XCUIApplication()
    app.launch()
    XCTAssertTrue(app.staticTexts["01000000001"].waitForExistence(timeout: 8))
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(
      app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
    app.activate()
    XCTAssertTrue(app.staticTexts["canceled"].waitForExistence(timeout: 6))
    app.terminate()
  }
  @MainActor func testChoice() throws {
    for (button, result) in [("통화 확인", "approval_unproven"), ("취소", "canceled")] {
      let app = XCUIApplication()
      app.launch()
      XCTAssertTrue(app.staticTexts["01000000001"].waitForExistence(timeout: 6))
      XCTAssertTrue(
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "010****0000"))
          .firstMatch.exists)
      XCTAssertTrue(app.links.count == 0)
      XCTAssertTrue(app.buttons[button].waitForExistence(timeout: 2))
      app.buttons[button].tap()
      XCTAssertTrue(app.staticTexts[result].waitForExistence(timeout: 4))
      app.terminate()
    }
  }
}
