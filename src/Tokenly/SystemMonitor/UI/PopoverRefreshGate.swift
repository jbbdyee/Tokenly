import Combine
import SwiftUI

/// Passes the store's change signal to a popover only while that popover is on screen (TODO 19).
///
/// A `.window` style MenuBarExtra keeps a popover's view after it closes, so a popover that observed
/// `SystemMonitorStore` directly recomputed its `body` on every 1 s publish even when nobody could see it.
/// The popover now holds the store as a plain value and observes this gate instead: closed → nothing is passed on,
/// closed → open → one signal so it shows the latest values, open → every store change is passed on.
/// Main thread only (the store publishes and the window reports there).
final class PopoverRefreshGate: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private(set) var isVisible = false
    private var subscription: AnyCancellable?

    init<Source: Publisher>(source: Source) where Source.Failure == Never {
        subscription = source.sink { [weak self] _ in
            guard let self, self.isVisible else { return }
            self.objectWillChange.send()
        }
    }

    @MainActor convenience init(store: SystemMonitorStore) {
        self.init(source: store.objectWillChange)
    }

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible { objectWillChange.send() }
    }
}
