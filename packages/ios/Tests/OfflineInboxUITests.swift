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

#if OFFLINE_UI_TEST_HOST
extension OfflineInboxUITests {
    @MainActor func testReferenceTimelineFirstPage() { measureTimeline(reference: true, scroll: false) }
    @MainActor func testCandidateTimelineFirstPage() { measureTimeline(reference: false, scroll: false) }
    @MainActor func testReferenceTimelineScrollAndMemory() { measureTimeline(reference: true, scroll: true) }
    @MainActor func testCandidateTimelineScrollAndMemory() { measureTimeline(reference: false, scroll: true) }

    @MainActor
    private func measureTimeline(reference: Bool, scroll: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.agentwechat.xiaomei.offline-ui")
        app.launchArguments = ["--offline-timeline-benchmark", "-AppleLanguages", "(zh-Hans)"]
        if reference { app.launchArguments.append("--offline-timeline-unbounded") }
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        let metrics: [any XCTMetric] = scroll
            ? [XCTOSSignpostMetric.scrollingAndDecelerationMetric, XCTMemoryMetric(application: app)]
            : [XCTClockMetric()]
        measure(metrics: metrics, options: options) {
            app.launch()
            let open = app.buttons["offline.timeline.open"]
            XCTAssertTrue(open.waitForExistence(timeout: 240), "Offline fixture did not open")
            let last = app.staticTexts["样本消息 2400"]
            if scroll {
                open.tap()
                XCTAssertTrue(last.waitForExistence(timeout: 12))
                startMeasuring()
                for _ in 0..<24 { app.swipeDown(velocity: .fast) }
                stopMeasuring()
            } else {
                startMeasuring()
                open.tap()
                XCTAssertTrue(last.waitForExistence(timeout: 12))
                stopMeasuring()
            }
            app.terminate()
        }
    }
}
#endif
