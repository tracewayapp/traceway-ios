import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Darwin)
import Darwin
#endif

enum DeviceInfoCollector {

    static let attributeKeyOrder = [
        "os.name", "os.version", "device.model", "device.manufacturer",
        "device.brand", "device.systemVersion", "device.isPhysical",
        "device.locale", "runtime.version", "telemetry.sdk.language",
        "screen.resolution", "screen.density", "device.ip",
    ]

    /// What UIKit says of the device and its screen. It is asked on the main
    /// thread.
    struct UIFacts {
        var systemVersion: String
        var screen: (resolution: String?, density: String?, formFactor: String?)
    }

    /// The UIKit facts when this is the main thread (two property reads);
    /// nil off it. `initialize` reads them on the app's main thread and
    /// hands them to `collect`, which runs on the client's queue.
    static func uiFacts() -> UIFacts? {
        guard Thread.isMainThread else { return nil }
        return UIFacts(systemVersion: systemVersion(), screen: screenInfo())
    }

    static func collectSync() -> [String: String] {
        collect(uiFacts: uiFacts())
    }

    /// The device information. Without `uiFacts` (the SDK was started off
    /// the main thread) the screen is asked of the main thread, and left out
    /// when it does not answer within half a second.
    static func collect(uiFacts: UIFacts?) -> [String: String] {
        var info: [String: String] = [:]
        info["os.name"] = "ios"
        let version = uiFacts?.systemVersion ?? systemVersion()
        // The bare version, as on Android: `os.name` says the platform.
        info["os.version"] = version
        info["device.systemVersion"] = "iOS \(version)"
        info["device.model"] = hardwareModel()
        info["device.manufacturer"] = "Apple"
        info["device.brand"] = "Apple"
        info["device.isPhysical"] = isPhysicalDevice() ? "true" : "false"
        info["device.locale"] = normalizedLocale()
        info["runtime.version"] = swiftRuntimeVersion()
        info["telemetry.sdk.language"] = "swift"

        if let major = version.split(separator: ".").first, !major.isEmpty {
            info["os.major"] = String(major)
        }

        let screen = uiFacts?.screen ?? screenInfo()
        if let resolution = screen.resolution { info["screen.resolution"] = resolution }
        if let density = screen.density { info["screen.density"] = density }
        if let formFactor = screen.formFactor { info["device.form_factor"] = formFactor }

        return info
    }

    static func collectAsync() -> [String: String] {
        var info: [String: String] = [:]
        if let ip = firstNonLoopbackIPv4() { info["device.ip"] = ip }
        return info
    }

    private static func systemVersion() -> String {
        #if canImport(UIKit)
        return UIDevice.current.systemVersion
        #else
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        #endif
    }

    static func hardwareModel() -> String {
        #if targetEnvironment(simulator)
        if let id = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return id
        }
        #endif
        #if canImport(Darwin)
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var machine = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        return String(cString: machine)
        #else
        return ""
        #endif
    }

    private static func isPhysicalDevice() -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    private static func normalizedLocale() -> String {
        let identifier = Locale.current.identifier
        if identifier.isEmpty { return "en_US" }

        return identifier.replacingOccurrences(of: "-", with: "_")
    }

    private static func swiftRuntimeVersion() -> String {
        #if swift(>=6.0)
        return "Swift 6"
        #elseif swift(>=5.10)
        return "Swift 5.10"
        #elseif swift(>=5.9)
        return "Swift 5.9"
        #else
        return "Swift"
        #endif
    }

    private static func screenInfo() -> (resolution: String?, density: String?, formFactor: String?) {
        #if canImport(UIKit)
        let read: () -> (String?, String?, String?) = {
            let screen = UIScreen.main
            let scale = screen.scale
            let bounds = screen.bounds
            let width = Int(saturating: Double(bounds.width * scale).rounded())
            let height = Int(saturating: Double(bounds.height * scale).rounded())
            let formFactor = UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone"
            return ("\(width)x\(height)", String(format: "%.1f", scale), formFactor)
        }
        if Thread.isMainThread { return read() }
        // `UIScreen` is read on the main thread, but never with `main.sync`:
        // an app that waits on main for `initialize` (a dispatch group, a
        // semaphore) would deadlock at launch. Without an answer soon the
        // screen is left out.
        let result = Locked<(String?, String?, String?)>((nil, nil, nil))
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            result.value = read()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.5)
        return result.value
        #else
        return (nil, nil, nil)
        #endif
    }

    private static func firstNonLoopbackIPv4() -> String? {
        #if !canImport(Darwin)
        return nil
        #else
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            let interface = ptr.pointee
            let flags = Int32(interface.ifa_flags)
            if let addr = interface.ifa_addr,
               (flags & IFF_UP) == IFF_UP,
               (flags & IFF_LOOPBACK) == 0,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &host, socklen_t(host.count),
                    nil, 0,
                    NI_NUMERICHOST
                )
                if result == 0 {
                    let ip = String(cString: host)
                    if !ip.isEmpty, ip != "127.0.0.1" {
                        return ip
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return nil
        #endif
    }
}
