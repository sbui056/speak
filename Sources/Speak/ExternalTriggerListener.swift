import Foundation
import SpeakCore

/// Lets another app or script (Hammerspoon, Shortcuts, a Stream Deck) start and
/// stop dictation without simulating the hotkey. Listens for the distributed
/// notifications io.github.sbui056.speak.toggle, .start, and .stop.
///
/// Any process running as this user can post them, the same trust level as the
/// synthetic key events such a tool would post otherwise.
@MainActor
final class ExternalTriggerListener: NSObject {
    private let handler: @MainActor (ExternalTrigger) -> Void

    init(handler: @escaping @MainActor (ExternalTrigger) -> Void) {
        self.handler = handler
    }

    func start() {
        let center = DistributedNotificationCenter.default()
        for trigger in ExternalTrigger.allCases {
            // Deliver immediately: a menu-bar app is rarely active, and the default
            // behavior would hold or coalesce notifications until it is.
            center.addObserver(self, selector: #selector(received(_:)),
                               name: Notification.Name(trigger.notificationName), object: nil,
                               suspensionBehavior: .deliverImmediately)
        }
        Log.session.info("external trigger listening")
    }

    @objc private nonisolated func received(_ notification: Notification) {
        let name = notification.name.rawValue
        // Registered on the main thread's run loop, so this arrives on the main thread.
        MainActor.assumeIsolated {
            guard let trigger = ExternalTrigger.allCases.first(where: { $0.notificationName == name }) else { return }
            handler(trigger)
        }
    }
}
