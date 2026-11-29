import Foundation

/// Who records the screen in this process. One wireframe recorder at a
/// time: a second one would read the view tree again for every change and
/// record every touch twice. The first to ask keeps the screen until it
/// lets go: a `TracewayClient` with `screenCapture` (its platform hooks), or
/// the replay engine that runs without a client (`TracewayReplay`).
/// Thread-safe.
enum ScreenClaim {
    private static let holder = Locked<ObjectIdentifier?>(nil)

    /// Whether `owner` records the screen from now on: it was free, or
    /// `owner` held it already.
    static func take(_ owner: ObjectIdentifier) -> Bool {
        holder.withValue { current in
            if let current = current, current != owner { return false }
            current = owner
            return true
        }
    }

    /// Frees the screen when `owner` holds it.
    static func release(_ owner: ObjectIdentifier) {
        holder.withValue { current in
            if current == owner { current = nil }
        }
    }

    static var isTaken: Bool { holder.value != nil }
}
