#if canImport(UIKit)
#if canImport(SwiftUI)
import SwiftUI
#endif
import UIKit
import XCTest
@testable import Traceway

/// What a recorded tap says about real UIKit views: a masked view's text and
/// label stay out of it, and a mask marker in the accessibility identifier
/// is not reported as the view's id. Runs on the iOS Simulator.
final class UIKitTapPathTests: WireframeViewTestCase {
    private func tap(_ view: UIView) throws -> TapTarget {
        let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
        let path = try XCTUnwrap(UIViewPath.at(point, in: window), "a path to \(view)")
        return try XCTUnwrap(describeTap(path))
    }

    private func button(_ title: String, _ frame: CGRect, identifier: String? = nil) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.frame = frame
        button.accessibilityIdentifier = identifier
        return button
    }

    func testMaskMarkersKeepTextOutOfTapsAndAreNoIds() throws {
        let card = UIView(frame: CGRect(x: 20, y: 100, width: 300, height: 60))
        card.accessibilityIdentifier = "traceway-mask"
        let pay = button("Pay 4242", CGRect(x: 10, y: 10, width: 200, height: 40))
        pay.accessibilityLabel = "Pay with card 4242"
        card.addSubview(pay)
        let pin = button("PIN 9876", CGRect(x: 20, y: 200, width: 200, height: 40), identifier: "traceway-blank")
        let plain = button("Continue", CGRect(x: 20, y: 300, width: 200, height: 40), identifier: "continue-button")
        show(card, pin, plain)

        for (view, secret) in [(pay as UIView, "4242"), (pin as UIView, "9876")] {
            let target = try tap(view)
            XCTAssertNil(target.text, "a masked view's text stays out")
            XCTAssertNil(target.label, "and so does its label")
            XCTAssertNil(target.id, "a mask marker is not an id")
            XCTAssertFalse(target.selector.contains("traceway"), target.selector)
            XCTAssertFalse(target.selector.contains(secret), target.selector)
        }
        let named = try tap(plain)
        XCTAssertEqual(named.id, "continue-button")
        XCTAssertEqual(named.text, "Continue")
        XCTAssertTrue(named.selector.hasSuffix("#continue-button"), named.selector)
    }

    #if canImport(SwiftUI)
    /// IOS2-13: a SwiftUI control has no view of its own; one named with
    /// `.tracewayIdentifier` is recorded by that name, the innermost named
    /// view under the finger winning, and click selectors match it.
    func testASwiftUIButtonWithATracewayIdentifierIsNamedByIt() throws {
        let host = UIHostingController(rootView: ZStack(alignment: .topLeading) {
            Color.white
            VStack(spacing: 40) {
                Button("Pay now") {}
                    .frame(width: 200, height: 44)
                    .tracewayIdentifier("pay")
                Text("Not named").frame(width: 200, height: 44)
            }
            .padding(20)
            .tracewayIdentifier("card")
            .position(x: 195, y: 300)
        }.ignoresSafeArea())
        window.rootViewController = host
        settle(0.3)

        let markers = allViews(host.view).compactMap { $0 as? TracewayIdentifierMarkerView }
        let pay = try XCTUnwrap(markers.first { $0.accessibilityIdentifier == "pay" }, "the modifier made a marker")
        XCTAssertFalse(pay.isUserInteractionEnabled)
        let center = pay.convert(CGPoint(x: pay.bounds.midX, y: pay.bounds.midY), to: window)
        let path = try XCTUnwrap(UIViewPath.at(center, in: window))
        let target = try XCTUnwrap(describeTap(path))
        XCTAssertEqual(target.id, "pay")
        XCTAssertTrue(target.selector.hasSuffix("#pay"), target.selector)
        XCTAssertEqual(ViewSelector.parse("#pay")?.matches(path), true)
        XCTAssertEqual(ViewSelector.parse("[identifier=\"pay\"]")?.matches(path), true)

        // Inside the card but outside the button: the card.
        let card = try XCTUnwrap(markers.first { $0.accessibilityIdentifier == "card" })
        let cardFrame = card.convert(card.bounds, to: window)
        let below = CGPoint(x: center.x, y: cardFrame.maxY - 30)
        XCTAssertFalse(pay.convert(pay.bounds, to: window).contains(below))
        let cardTap = try XCTUnwrap(describeTap(try XCTUnwrap(UIViewPath.at(below, in: window))))
        XCTAssertEqual(cardTap.id, "card")
    }

    private func allViews(_ root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap(allViews)
    }
    #endif

    func testTheMaskPropertyKeepsTextOutOfTaps() throws {
        let pay = button("Pay 4242", CGRect(x: 20, y: 100, width: 200, height: 40), identifier: "pay")
        pay.tracewayMask = .blur
        let secureView = UITextView(frame: CGRect(x: 20, y: 160, width: 200, height: 50))
        secureView.isSecureTextEntry = true
        secureView.text = "secret token"
        secureView.accessibilityLabel = "Secret Token"
        show(pay, secureView)
        let target = try tap(pay)
        XCTAssertNil(target.text)
        XCTAssertNil(target.label)
        XCTAssertEqual(target.id, "pay", "a real identifier still names the view")
        let secureTarget = try tap(secureView)
        XCTAssertNil(secureTarget.text)
        XCTAssertNil(secureTarget.label)
    }

    /// Naming the view under a tap hit-tests the window once more. The
    /// app's `hitTest(_:with:)` overrides are called with the tap's event,
    /// as UIKit calls them: never with nil in its place, which an override
    /// that unwraps its event would crash on.
    func testTheTapsPathIsHitTestedWithTheTapsEvent() throws {
        let view = EventRecordingView(frame: CGRect(x: 20, y: 100, width: 200, height: 80))
        show(view)
        let event = UIEvent()
        let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
        let path = try XCTUnwrap(TouchTracker.path(at: point, in: window, view: nil, event: event))
        XCTAssertTrue(path.views.first === view)
        XCTAssertEqual(view.hitTests, 1, "one hit test more per tap")
        XCTAssertEqual(view.withoutTheEvent, 0, "hit tests that did not get the tap's event")
    }

    /// The same for `TracewayReplay`, which names every tap for `onTap`
    /// (the React Native SDK listens there): the view under the finger is
    /// found with the tap's event, never with nil in its place.
    func testTheReplayEnginesTapIsHitTestedWithTheTapsEvent() throws {
        TracewayClient.resetForTesting()
        ReplayEngine.resetForTesting()
        defer { ReplayEngine.resetForTesting() }
        let view = EventRecordingView(frame: CGRect(x: 20, y: 100, width: 200, height: 80))
        show(view)
        // The engine with the recorder itself, so it is given the app's
        // events; nothing is uploaded or kept on disk.
        XCTAssertNotNil(ReplayEngine.start(
            options: TracewayReplayOptions(token: "token", baseUrl: "https://traceway.example.com", persistToDisk: false),
            overrides: ReplayEngine.Overrides(transport: FakeHTTP())
        ))
        var taps: [TracewayTap] = []
        TracewayReplay.onTap = { taps.append($0) }
        let events = try XCTUnwrap(AppEventHooks.replay, "the engine is given the app's events")
        let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
        let touch = FakeTouch(window: window, at: point)
        for phase in [UITouch.Phase.began, .ended] {
            touch.fakePhase = phase
            events.sendEvent(FakeEvent([touch]))
        }
        XCTAssertEqual(taps.count, 1, "the tap was reported")
        XCTAssertEqual(view.hitTests, 1, "one hit test more per tap")
        XCTAssertEqual(view.withoutTheEvent, 0, "hit tests that did not get the tap's event")
    }
}

/// Counts its hit tests, and those made without `expected`.
private final class EventRecordingView: UIView {
    var hitTests = 0
    var withoutTheEvent = 0

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        hitTests += 1
        if event == nil { withoutTheEvent += 1 }
        return super.hitTest(point, with: event)
    }
}
#endif
