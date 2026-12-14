import XCTest

@MainActor
final class GroundScanUITests: XCTestCase {
    override func setUp() async throws { continueAfterFailure = false }

    private func percent(_ element: XCUIElement) -> Int? {
        let digits = element.label.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return digits.last
    }

    func testFirstRunListsSensorsAndLeadsToTheModeScreen() {
        let app = XCUIApplication()
        app.launchArguments = ["-resetFirstRun", "-resetStore"]
        app.launch()
        XCTAssertTrue(app.staticTexts["What it records"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Privacy"].exists)
        // The simulator has no LiDAR, and the first-run screen says so.
        XCTAssertTrue(app.staticTexts["LiDAR scanner: no"].exists)
        app.buttons["firstRunContinue"].tap()
        XCTAssertTrue(app.buttons["replay-field-65"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["startField"].isEnabled)
    }

    func testFieldReplayFillsInSavesAndOutlinesAPuddle() {
        let app = XCUIApplication()
        app.launchArguments = ["-skipFirstRun", "-resetStore", "-replayRate", "250"]
        app.launch()
        let replay = app.buttons["replay-field-65"]
        XCTAssertTrue(replay.waitForExistence(timeout: 20))
        replay.tap()
        let start = app.buttons["startMarker"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: start)
        wait(for: [enabled], timeout: 10)
        start.tap()

        // The top-down map fills in: coverage climbs while the replay runs.
        let coverage = app.descendants(matching: .any)["coverage"]
        XCTAssertTrue(coverage.waitForExistence(timeout: 10))
        var seen = [Int]()
        let finished = app.staticTexts["Replay finished"]
        let deadline = Date().addingTimeInterval(90)
        while !finished.exists, Date() < deadline {
            if let value = percent(coverage) { seen.append(value) }
            usleep(200_000)
        }
        XCTAssertTrue(finished.exists)
        let final = percent(coverage) ?? 0
        XCTAssertGreaterThanOrEqual(final, 95)
        XCTAssertLessThan(seen.first ?? 100, final, "Coverage should grow during the replay: \(seen)")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Pass '")).firstMatch.exists)

        app.buttons["markReturn"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["loopClosure"].waitForExistence(timeout: 5))
        app.buttons["finish"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["finalCoverage"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.descendants(matching: .any)["finalLoopClosure"].exists)
        app.buttons["save"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["saved"].waitForExistence(timeout: 10))
        app.buttons["done"].tap()

        app.tabBars.buttons["Library"].tap()
        let macs = app.descendants(matching: .any)["macs"].firstMatch
        XCTAssertTrue(macs.waitForExistence(timeout: 10))
        macs.tap()
        XCTAssertTrue(app.buttons["scan-pairing-code"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        let row = app.descendants(matching: .any)["scanRow"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.buttons["send"].waitForExistence(timeout: 10))
        let localSend = app.descendants(matching: .any)["local-send"].firstMatch
        XCTAssertTrue(localSend.waitForExistence(timeout: 10))
        localSend.tap()
        XCTAssertTrue(app.buttons["send-to-mac"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["send-to-mac"].isEnabled)
        app.navigationBars.buttons.firstMatch.tap()
        let puddles = app.buttons["puddles"]
        XCTAssertTrue(puddles.label.contains("Mark puddles"))
        puddles.tap()
        let map = app.descendants(matching: .any)["puddleMap"]
        XCTAssertTrue(map.waitForExistence(timeout: 10))
        for (x, y) in [(0.3, 0.3), (0.6, 0.3), (0.6, 0.6), (0.3, 0.6)] {
            map.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
        }
        app.buttons["closeOutline"].tap()
        XCTAssertTrue(app.staticTexts["puddleCount"].label.hasPrefix("1 outlined"))
        app.buttons["savePuddles"].tap()
        XCTAssertTrue(app.buttons["puddles"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["puddles"].label.contains("Edit puddle outlines"))
    }
}
