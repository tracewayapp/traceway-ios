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
}
#endif
