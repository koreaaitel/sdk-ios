import XCTest

#if targetEnvironment(simulator)
final class VoiceSampleTests: XCTestCase {
    @MainActor
    func testOfflineCallActions() {
        let app = XCUIApplication()
        app.launch()
        func snapshot(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = name + " hierarchy"
            tree.lifetime = .keepAlways
            add(tree)
        }
        func tap(_ identifier: String) {
            let button = app.buttons[identifier]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            XCTAssertTrue(button.isHittable)
            button.tap()
        }
        XCTAssertTrue(app.buttons["start"].waitForExistence(timeout: 6))
        snapshot("대기")
        tap("start")
        XCTAssertTrue(app.buttons["answer"].waitForExistence(timeout: 3))
        snapshot("착신")
        tap("answer")
        XCTAssertEqual(app.staticTexts["state"].label, "통화 중")
        snapshot("수락")
        tap("end")
        XCTAssertTrue(app.staticTexts["모의 통화 종료"].waitForExistence(timeout: 3))
        snapshot("종료")
        tap("start")
        tap("end")
        XCTAssertTrue(app.staticTexts["모의 전화 거절"].waitForExistence(timeout: 3))
        snapshot("거절")
        tap("start")
        tap("cancel")
        XCTAssertTrue(app.staticTexts["발신자 취소"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["start"].exists)
        snapshot("발신자 취소")
    }
}
#endif
