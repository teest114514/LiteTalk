import XCTest

final class OfflineInboxUITests: XCTestCase {
    @MainActor
    func testOpensFixtureConversation() throws {
        #if OFFLINE_UI_TEST_HOST
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.agentwechat.xiaomei.offline-ui")
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)"]
        app.launch()

        XCTAssertTrue(app.buttons["同步演示消息"].waitForExistence(timeout: 10))
        let conversation = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "林一")).firstMatch
        XCTAssertTrue(conversation.waitForExistence(timeout: 5))
        if !conversation.isHittable { app.swipeUp() }
        conversation.tap()

        XCTAssertTrue(app.navigationBars["林一"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["周六下午两点，门口见。"].waitForExistence(timeout: 5))
        #else
        throw XCTSkip("Only the isolated OfflineUI configuration runs this test.")
        #endif
    }
}
