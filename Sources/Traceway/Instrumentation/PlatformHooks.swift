import Foundation
import OpenTelemetryApi
import TracewaySignalSupport
#if canImport(UIKit)
import UIKit
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(URLSessionInstrumentation)
import URLSessionInstrumentation
#endif

extension TracewayClient {
    /// Crash handlers, app lifecycle, navigation, taps, network spans and
    /// the wireframe recorder. Tests get none of these unless they attach a
    /// replay source.
    func installPlatformHooks() {
        if let source = testReplaySource {
            attachReplaySource(source)
            return
        }
        guard !isTesting else { return }
        installProcessCapture()
        #if canImport(ObjectiveC)
        NSExceptionHandler.install { exception in TracewayClient.shared?.captureFatalException(exception) }
        #endif
        installExitAndLogCapture()
        #if canImport(UIKit)
        PlatformHooks.install(self)
        #endif
        #if canImport(URLSessionInstrumentation)
        if options.captureNetwork { NetworkInstrumentation.install() }
        #endif
    }

    /// Why earlier runs ended (an `exit` marker, MetricKit) and the log
    /// lines the app writes (the unified log, standard output and error).
    private func installExitAndLogCapture() {
        if options.captureExitReasons, let directory = stateDirectoryForHooks {
            ExitMarker.install(directory: directory)
        }
        #if canImport(MetricKit) && os(iOS)
        if options.captureExitReasons, #available(iOS 14.0, *) { MetricKitSubscriber.install() }
        #endif
        #if canImport(OSLog)
        if options.captureLogs, #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *) {
            startLogCapture(OSLogReader(source: OSLogStoreSource(), since: Date()))
        }
        #endif
    }

    func stopProcessCapture() {
        StdoutCapture.uninstall(for: self)
        CrashReporter.uninstall(owner: ObjectIdentifier(self))
    }

    func uninstallPlatformHooks() {
        #if canImport(UIKit)
        let id = ObjectIdentifier(self)
        // Only this client's hooks: a client started since keeps its own.
        DispatchQueue.main.async { PlatformHooks.uninstall(for: id) }
        #endif
    }
}

#if canImport(UIKit)
/// The UIKit side of the SDK. Swizzles are installed once per process and
/// look up the running client on each call, so a restarted SDK keeps them.
final class PlatformHooks {
    private static var current: PlatformHooks?
    private static var swizzled = false
    private static var displaySwizzled = false

    /// Where background tasks begin and end; tests stand in for UIKit.
    static var backgroundTasks: BackgroundTasks = ApplicationBackgroundTasks()

    private weak var client: TracewayClient?
    private let clientId: ObjectIdentifier
    private var observers: [NSObjectProtocol] = []
    private var backgroundTask: BackgroundTask?
    let recorder: WireframeRecorder?
    let touches = TouchTracker()
    /// Frames, lifecycle and the main thread for the app performance metrics.
    let vitalsHost: UIKitVitalsHost?

    private init(client: TracewayClient) {
        self.client = client
        let id = ObjectIdentifier(client)
        clientId = id
        if client.options.screenCapture, !client.standalone, PlatformHooks.takeScreen(id) {
            let recorder = WireframeRecorder(
                maxFrames: max(2, client.options.maxBufferFrames),
                fps: client.options.effectiveFps,
                debug: client.options.debug
            )
            let screen = client.screen
            recorder.screenName = { screen.name }
            recorder.imageBudget = client.replay.budget
            self.recorder = recorder
        } else {
            recorder = nil
        }
        vitalsHost = client.vitals.map { UIKitVitalsHost(frames: $0.recordsMetrics) }
    }

    /// Whether the client `clientId` records the screen: not while the
    /// replay engine that runs without a client (`TracewayReplay`) does. The
    /// first of the two keeps the screen, and the log says so once.
    private static func takeScreen(_ clientId: ObjectIdentifier) -> Bool {
        if ScreenClaim.take(clientId) { return true }
        Log.once("screen claim", "screenCapture is off: TracewayReplay already records the screen in this process")
        return false
    }

    static func install(_ client: TracewayClient) {
        let work = {
            current?.removeObservers()
            current?.vitalsHost?.uninstall()
            // The screen is this client's now: the recorder of the one it
            // took over (still shutting down) stops capturing.
            current?.recorder?.stop()
            if let previous = current { ScreenClaim.release(previous.clientId) }
            let hooks = PlatformHooks(client: client)
            current = hooks
            hooks.addObservers()
            // The hang watchdog takes the main thread's stack from another
            // thread; it is noted here, on it.
            MainThreadStack.prepare()
            client.runForeground(UIApplication.shared.applicationState != .background)
            client.screen.viewportProvider = PlatformHooks.viewport
            client.screen.viewport = PlatformHooks.viewport()
            if !swizzled {
                swizzled = true
                AppEventHooks.client = AppEventHooks.Receiver(
                    sendEvent: { event in
                        if let hooks = PlatformHooks.active { hooks.touches.handle(event, hooks: hooks) }
                    },
                    viewDidAppear: { controller in PlatformHooks.active?.viewDidAppear(controller) }
                )
                AppEventHooks.install()
            }
            if client.vitals?.recordsMetrics == true, !displaySwizzled {
                displaySwizzled = true
                UIViewController.tracewaySwizzleDisplayStart()
            }
            if let recorder = hooks.recorder { client.attachReplaySource(recorder) }
            client.vitals?.start(host: hooks.vitalsHost)
            if client.options.debug, client.options.captureNavigation { hintSwiftUIScreens(client) }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// With `debug`, once, 10 s after the start: a SwiftUI app whose window
    /// holds a hosting controller records no screens by itself.
    private static func hintSwiftUIScreens(_ client: TracewayClient) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak client] in
            guarded("screen hint") {
                guard let client = client, client === TracewayClient.shared, !client.isShutdown,
                      client.screen.name == nil,
                      let root = WireframeRoots.screenWindow(of: WireframeRoots.visibleWindows())?.rootViewController,
                      String(describing: type(of: root)).hasPrefix("UIHostingController<")
                else { return }
                Log.debugOnce("swiftui screens", "no screen recorded yet: this is a SwiftUI app, add "
                    + ".tracewayScreen(\"/path\") to its screens")
            }
        }
    }

    /// Set once a `.tracewayScreen` modifier has named a screen: from then
    /// on hosting controllers are not screens, so an explicit name is not
    /// replaced a moment later by the hosting controller's. Main thread.
    static var explicitScreens = false

    static func uninstall(for clientId: ObjectIdentifier) {
        guard let hooks = current, hooks.clientId == clientId else { return }
        hooks.removeObservers()
        hooks.vitalsHost?.uninstall()
        hooks.recorder?.stop()
        ScreenClaim.release(clientId)
        current = nil
    }

    static var active: PlatformHooks? {
        guard let hooks = current, let client = hooks.client, client === TracewayClient.shared,
              !client.isShutdown
        else { return nil }
        return hooks
    }

    var activeClient: TracewayClient? { PlatformHooks.active === self ? client : nil }

    private func addObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in guarded("didEnterBackground") { self?.didEnterBackground() } })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in guarded("willEnterForeground") { self?.client?.appResumed() } })
        observers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guarded("willTerminate") {
                self?.client?.appTerminating()
                self?.client?.flush(timeout: 2)
            }
        })
    }

    private func removeObservers() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// The app may be killed in the background: what is ready leaves under
    /// a background task, and the buffer is saved. The task is held by the
    /// flush's completion and by its expiration handler, not by the hooks:
    /// it ends even when the hooks are gone first (a shutdown, or a newer
    /// client), since iOS kills an app whose task is still open when its
    /// time runs out.
    private func didEnterBackground() {
        guard let client = client else { return }
        let task: BackgroundTask
        if let open = backgroundTask, open.isOpen {
            task = open
        } else {
            task = BackgroundTask(PlatformHooks.backgroundTasks, name: "Traceway flush")
            backgroundTask = task
        }
        client.appPaused { DispatchQueue.main.async { task.end() } }
    }

    // MARK: - Navigation

    /// The size of the key window (or the first one in front), in points,
    /// as issues carry it (`viewport`). Main thread only.
    static func viewport() -> String? {
        let windows = WireframeRoots.visibleWindows()
        guard let window = WireframeRoots.screenWindow(of: windows) else { return nil }
        let size = window.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        return "\(Int(saturating: Double(size.width).rounded()))x\(Int(saturating: Double(size.height).rounded()))"
    }

    private var lastScreen: (path: String, at: TimeInterval)?

    func viewDidAppear(_ controller: UIViewController) {
        tw_mark_screen_changed()
        // The new screen in the replay as soon as the main thread is free.
        recorder?.screenChanged()
        guard let client = activeClient, client.options.captureNavigation,
              let path = PlatformHooks.screenPath(for: controller)
        else { return }
        let now = Date().timeIntervalSince1970
        if let last = lastScreen, last.path == path, now - last.at < 0.3 { return }
        let from = lastScreen?.path
        lastScreen = (path, now)
        let action = controller.isMovingToParent || controller.isBeingPresented ? "push" : "pop"
        if let viewport = PlatformHooks.viewport() { client.screen.viewport = viewport }
        let displayStart = controller.tracewayDisplayStartMs
        controller.tracewayDisplayStartMs = nil
        client.recordNavigation(to: path, action: action, from: from, time: Date(), displayStartMs: displayStart)
    }

    /// A view controller begins to load its view (`load`) or to appear: the
    /// start of its time to initial display. A view loaded long before it
    /// appears counts from its appearance.
    func displayStarting(_ controller: UIViewController, load: Bool) {
        guard let client = activeClient, client.vitals?.recordsMetrics == true else { return }
        let now = Clock.nowMs()
        if load {
            controller.tracewayDisplayStartMs = now
        } else if let start = controller.tracewayDisplayStartMs, now - start <= 10_000 {
            return
        } else {
            controller.tracewayDisplayStartMs = now
        }
    }

    /// `/` and the name of a screen's view controller, or of the SwiftUI
    /// view a hosting controller shows. Containers, child view controllers
    /// and the system's own controllers are not screens.
    static func screenPath(for controller: UIViewController) -> String? {
        if controller is UINavigationController || controller is UITabBarController
            || controller is UISplitViewController || controller is UIPageViewController {
            return nil
        }
        if let parent = controller.parent,
           !(parent is UINavigationController || parent is UITabBarController
               || parent is UISplitViewController || parent is UIPageViewController) {
            return nil
        }
        let name = String(describing: type(of: controller))
        if name.hasPrefix("UIHostingController<") {
            if explicitScreens { return nil }
            var inner = String(name.dropFirst("UIHostingController<".count).dropLast())
            while inner.hasPrefix("ModifiedContent<") {
                inner = String(inner.dropFirst("ModifiedContent<".count))
                if let comma = inner.firstIndex(of: ",") { inner = String(inner[..<comma]) }
            }
            let type = selectorTypeName(inner)
            return type.isEmpty || type == "AnyView" ? nil : "/" + type
        }
        if name.hasPrefix("_") { return nil }
        if Bundle(for: type(of: controller)).bundlePath.contains("/System/Library/") { return nil }
        let type = selectorTypeName(name)
        return type.isEmpty ? nil : "/" + type
    }
}

/// Turns touches into replay pointer events and taps.
final class TouchTracker {
    private var touches: [ObjectIdentifier: (start: CGPoint, time: TimeInterval, id: Int)] = [:]
    private var nextId = 1

    func handle(_ event: UIEvent, hooks: PlatformHooks) {
        guard event.type == .touches, let all = event.allTouches, let client = hooks.activeClient else { return }
        // The replay's pointers, in the coordinates of the window its frames
        // show; taps below are hit-tested in their own window.
        hooks.recorder?.handle(event)
        for touch in all {
            guard let window = touch.window else { continue }
            if ClassInfo.of(window).isKeyboardWindow {
                // Typing is activity; which key was pressed is not recorded.
                if touch.phase == .began { client.markActivity() }
                continue
            }
            let point = touch.location(in: window)
            let key = ObjectIdentifier(touch)
            switch touch.phase {
            case .began:
                let id = nextId
                nextId += 1
                touches[key] = (point, touch.timestamp, id)
                client.markActivity()
            case .ended:
                guard let began = touches.removeValue(forKey: key) else { continue }
                let tap = TapGesture.isTap(
                    dx: Double(point.x - began.start.x), dy: Double(point.y - began.start.y),
                    durationMs: millisecondsSaturating(touch.timestamp - began.time)
                )
                if tap { self.tap(at: point, in: window, view: touch.view, event: event, client: client) }
            case .cancelled:
                touches.removeValue(forKey: key)
            default:
                break
            }
        }
        if touches.count > 32 { touches.removeAll() }
    }

    private func tap(at point: CGPoint, in window: UIWindow, view: UIView?, event: UIEvent, client: TracewayClient) {
        let (recordTaps, selectors) = client.interaction.snapshot
        guard recordTaps || !selectors.isEmpty else { return }
        guard let path = TouchTracker.path(at: point, in: window, view: view, event: event) else { return }
        let target = recordTaps ? describeTap(path) : nil
        var matched: Set<String> = []
        for selector in selectors where ViewSelector.parse(selector)?.matches(path) == true {
            matched.insert(selector)
        }
        client.recordTap(target: target, x: Double(point.x), y: Double(point.y), matched: matched)
    }
}

extension TouchTracker {
    /// The views under a tap, found with the tap's own event; the view the
    /// touch began in when the hit test finds none.
    static func path(at point: CGPoint, in window: UIWindow, view: UIView?, event: UIEvent) -> UIViewPath? {
        UIViewPath.at(point, in: window, event: event) ?? view.map { UIViewPath(leaf: $0) }
    }
}

/// `UIApplication`'s background tasks.
protocol BackgroundTasks: AnyObject {
    func begin(name: String, expiration: @escaping () -> Void) -> UIBackgroundTaskIdentifier
    func end(_ task: UIBackgroundTaskIdentifier)
}

final class ApplicationBackgroundTasks: BackgroundTasks {
    func begin(name: String, expiration: @escaping () -> Void) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
    }

    func end(_ task: UIBackgroundTaskIdentifier) {
        UIApplication.shared.endBackgroundTask(task)
    }
}

/// One background task, ended exactly once: by whichever comes first of
/// the work finishing and the system's expiration. Main thread only.
final class BackgroundTask {
    private let tasks: BackgroundTasks
    private var id: UIBackgroundTaskIdentifier = .invalid

    init(_ tasks: BackgroundTasks, name: String) {
        self.tasks = tasks
        // The handler holds the task until it ends; then UIKit lets it go.
        id = tasks.begin(name: name) { self.end() }
    }

    var isOpen: Bool { id != .invalid }

    func end() {
        guard id != .invalid else { return }
        let ending = id
        id = .invalid
        tasks.end(ending)
    }
}

/// Method swizzling that keeps the method it replaces whole: the
/// replacement runs Traceway's part, then calls the implementation that was
/// there before, once, with the selector it was called with. A hook
/// installed before Traceway's that relies on `_cmd` (forwarding to
/// `forwardInvocation:`, swizzlers keyed by selector) keeps working, which
/// exchanging implementations with a `traceway_` method broke.
enum Swizzle {
    private static let lock = NSLock()
    private static var done = Set<String>()

    /// Replaces `selector` on `cls` with the block `make` returns for the
    /// original implementation. Once per class and selector; false when the
    /// class has no such method or it was replaced already. A method `cls`
    /// only inherits is added to it, so the superclass keeps its own.
    @discardableResult
    static func replace(_ cls: AnyClass, _ selector: Selector, _ make: (IMP) -> Any) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(NSStringFromClass(cls)) \(NSStringFromSelector(selector))"
        guard !done.contains(key), let method = class_getInstanceMethod(cls, selector) else { return false }
        done.insert(key)
        let original = method_getImplementation(method)
        let replacement = imp_implementationWithBlock(make(original))
        if !class_addMethod(cls, selector, replacement, method_getTypeEncoding(method)) {
            method_setImplementation(method, replacement)
        }
        return true
    }
}

private typealias VoidIMP = @convention(c) (AnyObject, Selector) -> Void
private typealias ActionIMP = @convention(c) (AnyObject, Selector, NSString) -> AnyObject?
private typealias AnimationIMP = @convention(c) (AnyObject, Selector, CAAnimation, NSString?) -> Void

/// What tells the wireframe that something on screen may have changed,
/// the way a draw callback does on Android and Flutter: Core Animation looks
/// up an action for every animatable layer property that changes (frame,
/// colour, opacity, contents, …), a layer that needs layout or drawing
/// asks for it, and an animation added by hand (a shake, a pulse) shows a
/// change no property makes. Each bumps `tw_screen_changes()` (one atomic
/// increment) and calls the method it replaced; the capture reads the
/// screen only after a change. Installed once, when a recorder starts.
/// Not heard of: a property changed with actions disabled
/// (`CATransaction.setDisableActions(true)`), for which Core Animation
/// looks up no action; it is in the replay with the next change that is.
enum ScreenChangeHooks {
    private static let once = Locked(false)

    /// How many times the screen was marked changed so far.
    static var changes: UInt64 { UInt64(tw_screen_changes()) }

    static func install() {
        let first = once.withValue { done -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        let needs = [#selector(CALayer.setNeedsLayout), #selector(CALayer.setNeedsDisplay as (CALayer) -> () -> Void)]
        for selector in needs {
            Swizzle.replace(CALayer.self, selector) { original in
                let call = unsafeBitCast(original, to: VoidIMP.self)
                let block: @convention(block) (AnyObject) -> Void = { layer in
                    tw_mark_screen_changed()
                    call(layer, selector)
                }
                return block
            }
        }
        let action = #selector(CALayer.action(forKey:))
        Swizzle.replace(CALayer.self, action) { original in
            let call = unsafeBitCast(original, to: ActionIMP.self)
            let block: @convention(block) (AnyObject, NSString) -> AnyObject? = { layer, key in
                tw_mark_screen_changed()
                return call(layer, action, key)
            }
            return block
        }
        let add = #selector(CALayer.add(_:forKey:))
        Swizzle.replace(CALayer.self, add) { original in
            let call = unsafeBitCast(original, to: AnimationIMP.self)
            let block: @convention(block) (AnyObject, CAAnimation, NSString?) -> Void = { layer, animation, key in
                tw_mark_screen_changed()
                call(layer, add, animation, key)
            }
            return block
        }
    }
}
private typealias BoolIMP = @convention(c) (AnyObject, Selector, Bool) -> Void
private typealias EventIMP = @convention(c) (AnyObject, Selector, UIEvent) -> Void

extension UIApplication {
    static func tracewaySwizzleSendEvent(on cls: UIApplication.Type = UIApplication.self) {
        let selector = #selector(UIApplication.sendEvent(_:))
        Swizzle.replace(cls, selector) { original in
            let call = unsafeBitCast(original, to: EventIMP.self)
            let block: @convention(block) (AnyObject, UIEvent) -> Void = { application, event in
                // Before the event is delivered, so the tap names what was
                // under the finger, not what the tap brings up.
                guarded("sendEvent") { AppEventHooks.sendEvent(event) }
                call(application, selector, event)
            }
            return block
        }
    }
}

private var displayStartKey: UInt8 = 0

extension UIViewController {
    /// When this controller began to load or appear (Unix ms), until its
    /// `viewDidAppear` hands it to the navigation.
    var tracewayDisplayStartMs: Int64? {
        get { (objc_getAssociatedObject(self, &displayStartKey) as? NSNumber)?.int64Value }
        set {
            objc_setAssociatedObject(self, &displayStartKey, newValue.map { NSNumber(value: $0) },
                                     .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    static func tracewaySwizzleDisplayStart(on cls: UIViewController.Type = UIViewController.self) {
        let didLoad = #selector(UIViewController.viewDidLoad)
        Swizzle.replace(cls, didLoad) { original in
            let call = unsafeBitCast(original, to: VoidIMP.self)
            let block: @convention(block) (AnyObject) -> Void = { controller in
                guarded("viewDidLoad") {
                    if let controller = controller as? UIViewController {
                        PlatformHooks.active?.displayStarting(controller, load: true)
                    }
                }
                call(controller, didLoad)
            }
            return block
        }
        let willAppear = #selector(UIViewController.viewWillAppear(_:))
        Swizzle.replace(cls, willAppear) { original in
            let call = unsafeBitCast(original, to: BoolIMP.self)
            let block: @convention(block) (AnyObject, Bool) -> Void = { controller, animated in
                guarded("viewWillAppear") {
                    if let controller = controller as? UIViewController {
                        PlatformHooks.active?.displayStarting(controller, load: false)
                    }
                }
                call(controller, willAppear, animated)
            }
            return block
        }
    }

    static func tracewaySwizzleViewDidAppear(on cls: UIViewController.Type = UIViewController.self) {
        let selector = #selector(UIViewController.viewDidAppear(_:))
        Swizzle.replace(cls, selector) { original in
            let call = unsafeBitCast(original, to: BoolIMP.self)
            let block: @convention(block) (AnyObject, Bool) -> Void = { controller, animated in
                call(controller, selector, animated)
                guarded("viewDidAppear") {
                    if let controller = controller as? UIViewController {
                        AppEventHooks.viewDidAppear(controller)
                    }
                }
            }
            return block
        }
    }
}

#if canImport(SwiftUI)
@available(iOS 13.0, *)
private struct TracewayScreenModifier: ViewModifier {
    let path: String
    let route: String?
    @State private var appeared = false

    func body(content: Content) -> some View {
        content.onAppear {
            guarded("tracewayScreen") {
                PlatformHooks.explicitScreens = true
                let navigation = ScreenAppearance.of(path, again: appeared, shown: TracewayClient.shared?.screen.name)
                appeared = true
                Traceway.recordNavigation(path, action: navigation.action, from: navigation.from, route: route)
            }
        }
    }
}

@available(iOS 13.0, *)
public extension View {
    /// Names this view as the screen `path` (`/orders/42`), with its route
    /// template when the router knows it (`/orders/:id`): each time it
    /// appears it is recorded as a navigation, `push` the first time and
    /// `pop` when it comes back, from the screen shown before. Navigation
    /// triggers match it, and the replay shows it as the address. Once a
    /// screen is named this way, hosting controllers are no longer recorded
    /// as screens of their own.
    func tracewayScreen(_ path: String, route: String? = nil) -> some View {
        modifier(TracewayScreenModifier(path: path, route: route))
    }
}
#endif
#endif

#if canImport(URLSessionInstrumentation)
/// URLSession requests as client spans, by the official opentelemetry-swift
/// instrumentation with the stable HTTP semantic conventions. Installed once
/// per process, with a tracer that is the running client's at each request:
/// requests are recorded while a client runs with `captureNetwork`, also
/// one started after a shutdown, never the SDK's own.
enum NetworkInstrumentation {
    private static var instrumentation: URLSessionInstrumentation?
    private static let lock = NSLock()

    static func install() {
        lock.lock()
        defer { lock.unlock() }
        guard instrumentation == nil else { return }
        let tracer = CurrentClientTracer { TracewayClient.shared?.tracer }
        var configuration = URLSessionInstrumentationConfiguration(
            shouldInstrument: { request in
                guard let client = TracewayClient.shared, client.options.captureNetwork,
                      let url = request.url?.absoluteString
                else { return false }
                return !client.isOwnRequest(url)
            },
            shouldInjectTracingHeaders: { request in
                guard let client = TracewayClient.shared, let url = request.url?.absoluteString else { return false }
                return client.propagatesTrace(to: url)
            },
            receivedResponse: { response, dataOrFile, span in
                guard let http = response as? HTTPURLResponse else { return }
                if http.statusCode >= 400 {
                    span.setAttribute(key: "error.type", value: .string("\(http.statusCode)"))
                }
                // `app.request.bytes` without a Content-Length header: what arrived.
                if http.value(forHTTPHeaderField: "Content-Length") == nil, let data = dataOrFile as? Data {
                    span.setAttribute(key: "http.response.body.size", value: .int(data.count))
                }
            },
            receivedError: { error, _, _, span in
                span.setAttribute(key: "error.type", value: .string(String(describing: type(of: error))))
            },
            tracer: tracer,
            semanticConvention: .stable
        )
        // Without a list the instrumentation looks through every class of
        // the process for URLSession delegates when it is installed, on the
        // thread that calls `initialize`: the runtime realizes every class
        // for it (56,000 in the test app, 1.1 to 1.4 s of the main thread
        // on a CI Simulator), and that was most of what `initialize` took.
        // Given its classes it looks through those only. A session's
        // delegate class is instrumented when the first task of the session
        // resumes, which the instrumentation does by itself, and a request
        // with a completion handler needs no delegate. What the scan found
        // besides are the instrumentation's own two task delegates: it
        // gives an `async` request one of them, and only an instrumented
        // one is told when the request is over (through the metrics
        // callback the instrumentation adds), so they are handed to it.
        configuration.delegateClassesToInstrument = ownDelegateClasses()
        instrumentation = URLSessionInstrumentation(configuration: configuration)
    }

    /// The task delegates the instrumentation makes for requests that have
    /// none (internal to it, so found by name). Without them an `async`
    /// request's span is begun and never ended.
    static let ownDelegateClassNames = ["URLSessionInstrumentation.AsyncTaskDelegate",
                                        "URLSessionInstrumentation.FakeDelegate"]

    static func ownDelegateClasses() -> [AnyClass] {
        ownDelegateClassNames.compactMap { NSClassFromString($0) }
    }

    /// The request spans begun and not ended yet (tests).
    static var unfinishedSpans: Int {
        lock.lock()
        defer { lock.unlock() }
        return instrumentation?.startedRequestSpans.count ?? 0
    }

    /// The requests the instrumentation holds: one for each task that
    /// resumed, until a delegate of its session is told the task is over
    /// (tests). They are private to the instrumentation, so they are read
    /// with a mirror, on the queue it changes them on; nil when a version
    /// of it keeps them elsewhere.
    static var keptRequests: Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let instrumentation = instrumentation else { return 0 }
        // Stored properties are read one by one, as asked for. Its queue is
        // looked for from the last one back, so the requests themselves are
        // not read before the queue is held.
        let fields = Mirror(reflecting: instrumentation).children
        var queue: DispatchQueue?
        var offset = fields.count - 1
        while offset >= 0, queue == nil {
            let field = fields[fields.index(fields.startIndex, offsetBy: offset)]
            if field.label == "queue" { queue = field.value as? DispatchQueue }
            offset -= 1
        }
        guard let held = queue else { return nil }
        return held.sync {
            for field in Mirror(reflecting: instrumentation).children where field.label == "requestMap" {
                return Mirror(reflecting: field.value).children.count
            }
            return nil
        }
    }
}
#endif
