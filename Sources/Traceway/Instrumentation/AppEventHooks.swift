#if canImport(UIKit)
import UIKit

/// Where the swizzles of `UIApplication.sendEvent` and
/// `UIViewController.viewDidAppear` (`PlatformHooks.swift`) deliver. `Swizzle`
/// replaces a method once per process, so the two parts of the SDK that need
/// these calls share this point: the hooks of a running `TracewayClient`
/// (`client`, set once) and the replay engine that runs without a client
/// (`replay`, set while `TracewayReplay` runs).
///
/// Both can be set at once only when the client records no screen: one
/// recorder holds the screen per process (`ScreenClaim`), so a touch never
/// reaches two recordings. Main thread only.
enum AppEventHooks {
    struct Receiver {
        /// An event the application is about to deliver.
        var sendEvent: (UIEvent) -> Void
        /// A view controller whose own `viewDidAppear` has run.
        var viewDidAppear: (UIViewController) -> Void
    }

    static var client: Receiver?
    static var replay: Receiver?

    /// Replaces both methods; the second and later calls change nothing.
    static func install() {
        UIApplication.tracewaySwizzleSendEvent()
        UIViewController.tracewaySwizzleViewDidAppear()
    }

    static func sendEvent(_ event: UIEvent) {
        client?.sendEvent(event)
        replay?.sendEvent(event)
    }

    static func viewDidAppear(_ controller: UIViewController) {
        client?.viewDidAppear(controller)
        replay?.viewDidAppear(controller)
    }
}
#endif
