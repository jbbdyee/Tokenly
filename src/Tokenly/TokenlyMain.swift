import AppKit
import Foundation

/// Process entry point. Command-line modes (`--statusline`, `--status`, `--connect`, `--disconnect`)
/// run and exit before any SwiftUI/AppKit object is created; every other launch (Finder, Dock, login
/// item, `open`) starts the menu bar app exactly as before.
@main
enum TokenlyMain {
    static func main() {
        if let status = BridgeCommand.runIfRequested(arguments: CommandLine.arguments) {
            exit(status)
        }
        if isTestHost() {
            runIdleTestHost()
            return
        }
        TokenlyApp.main()
    }

    /// XCTest launches this app (under the product bundle ID) only to host the unit tests, and tells it so
    /// through these variables. A user launch never has them.
    static func isTestHost(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
            .contains { environment[$0]?.isEmpty == false }
    }

    /// The test host only needs a running AppKit loop for XCTest to load the tests into. Nothing else
    /// starts: no menu bar item, no usage queries, no update check, and no read or write of the app's
    /// own preferences or Application Support folder, so tests never touch the installed app's data.
    private static func runIdleTestHost() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.run()
    }
}
