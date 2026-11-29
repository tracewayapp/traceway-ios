#if canImport(UIKit)
import UIKit
import XCTest
@testable import Traceway

/// One read of the screen is bounded: the walk stops after 3,000 views, so
/// a screen of any size cannot hold the main thread for longer than that
/// many views take. The frame is still recorded, cut off there. Runs on
/// the iOS Simulator.
final class WireframeNodeCapTests: WireframeViewTestCase {
    func testAScreenOfMoreViewsThanTheCapIsRecordedCutOff() throws {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        for index in 0..<4000 {
            let dot = UIView(frame: CGRect(x: CGFloat(index % 65) * 6, y: CGFloat(index / 65) * 12, width: 5, height: 10))
            dot.backgroundColor = .red
            container.addSubview(dot)
        }
        show(container)
        let nodes = allNodes(try screen()).count
        XCTAssertGreaterThan(nodes, 2000, "the frame is recorded")
        XCTAssertLessThanOrEqual(nodes, 3050, "one read walks at most 3,000 views")
    }

    /// The search for the markers of SwiftUI's `tracewayMask` is bounded
    /// too (6,000 views of a window). When it gives up, a marker may be
    /// among the views it did not reach: what the marker covers is not
    /// recorded unmasked for that.
    func testAMaskMarkerTheSearchDidNotReachStillMasks() throws {
        let card = UIView(frame: CGRect(x: 0, y: 100, width: 390, height: 60))
        let secret = label("Card 4242 4242", CGRect(x: 20, y: 10, width: 200, height: 24))
        let marker = TracewayMaskMarkerView(mode: .blur)
        marker.frame = secret.frame
        card.addSubview(secret)
        card.addSubview(marker)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        container.addSubview(card)
        // The rest of a large screen: views the search has to look at.
        for _ in 0..<6100 {
            let other = UIView(frame: CGRect(x: 0, y: 700, width: 4, height: 4))
            other.isHidden = true
            container.addSubview(other)
        }
        show(container)
        let texts = allTexts(try screen())
        XCTAssertFalse(texts.contains { $0.contains("4242") }, "\(texts)")
        XCTAssertTrue(texts.contains("**** **** ****"), "the card is in the frame, masked: \(texts)")
    }
}
#endif
