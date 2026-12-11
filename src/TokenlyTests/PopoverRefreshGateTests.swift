import Combine
import XCTest
@testable import Tokenly

/// TODO 19: a closed popover no longer recomputes on every store publish. The gate passes nothing on while closed,
/// one signal when it opens, and every change while open.
@MainActor
final class PopoverRefreshGateTests: XCTestCase {
    private var source: PassthroughSubject<Void, Never>!
    private var gate: PopoverRefreshGate!
    private var forwarded = 0
    private var subscription: AnyCancellable?

    override func setUp() {
        super.setUp()
        source = PassthroughSubject()
        gate = PopoverRefreshGate(source: source)
        forwarded = 0
        subscription = gate.objectWillChange.sink { [unowned self] in self.forwarded += 1 }
    }

    override func tearDown() {
        subscription = nil
        gate = nil
        source = nil
        super.tearDown()
    }

    func testClosedPopoverReceivesNothing() {
        XCTAssertFalse(gate.isVisible, "A popover view starts closed until its window reports")
        for _ in 0..<5 { source.send() }
        XCTAssertEqual(forwarded, 0)
        gate.setVisible(false)
        XCTAssertEqual(forwarded, 0, "Staying closed sends nothing")
    }

    func testOpeningSendsOnceSoTheLatestValuesShow() {
        source.send()
        gate.setVisible(true)
        XCTAssertEqual(forwarded, 1)
        gate.setVisible(true)
        XCTAssertEqual(forwarded, 1, "Repeated 'visible' reports (occlusion changes) do not send again")
    }

    func testOpenPopoverReceivesEveryChangeAndClosingStopsThem() {
        gate.setVisible(true)
        for _ in 0..<3 { source.send() }
        XCTAssertEqual(forwarded, 4, "1 for opening + 3 changes")
        gate.setVisible(false)
        for _ in 0..<3 { source.send() }
        XCTAssertEqual(forwarded, 4, "Closing sends nothing and stops passing changes on")
        gate.setVisible(true)
        XCTAssertEqual(forwarded, 5, "Opening again sends once")
    }
}
