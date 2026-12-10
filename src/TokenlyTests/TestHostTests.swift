import AppKit
import XCTest
@testable import Tokenly

/// The app XCTest launches carries the product bundle ID, so it must stay idle: a full launch used to write the
/// installed app's preferences (its update-check record) and could start real usage queries during tests.
final class TestHostTests: XCTestCase {
    func testDetectsEachXCTestVariable() {
        for key in ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"] {
            XCTAssertTrue(TokenlyMain.isTestHost(environment: [key: "/tmp/x"]), key)
        }
    }

    func testUserLaunchIsNotATestHost() {
        XCTAssertFalse(TokenlyMain.isTestHost(environment: [:]))
        XCTAssertFalse(TokenlyMain.isTestHost(environment: ["PATH": "/usr/bin", "HOME": "/Users/x"]))
        XCTAssertFalse(TokenlyMain.isTestHost(environment: ["XCTestConfigurationFilePath": ""]))
    }

    /// This run itself: the guard fired and the host took the idle path, not the menu bar app.
    @MainActor
    func testThisRunUsesTheIdleHost() {
        XCTAssertTrue(TokenlyMain.isTestHost())
        XCTAssertEqual(NSApp.activationPolicy(), .prohibited)
    }
}
