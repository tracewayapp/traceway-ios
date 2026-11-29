import Foundation
import XCTest
@testable import Traceway

/// The parts of React Native's wireframe that need no UIKit: what a class
/// is by its names, the border read back from the image React Native draws
/// it into, and the corners of a mask path. The converters are tested on
/// the Simulator (`ReactNativeWireframeViewTests`).
final class WireframeReactNativeTests: XCTestCase {
    // MARK: - Classes by name

    func testFabricClassesAreKnownByTheNamesOfTheirChain() {
        let view = ["RCTViewComponentView", "UIView", "UIResponder", "NSObject"]
        XCTAssertEqual(ReactNativeRole.of(classNames: view), .view)
        XCTAssertEqual(ReactNativeRole.of(classNames: ["RCTParagraphComponentView"] + view), .paragraph)
        XCTAssertEqual(ReactNativeRole.of(classNames: ["RCTImageComponentView"] + view), .view)
        XCTAssertEqual(ReactNativeRole.of(classNames: ["RCTScrollViewComponentView"] + view), .view)
        XCTAssertEqual(ReactNativeRole.of(classNames: ["RCTParagraphTextView", "UIView", "UIResponder", "NSObject"]),
                       .paragraphDrawing)
        XCTAssertEqual(ReactNativeRole.of(classNames: ["RCTUITextView", "UITextView", "UIScrollView", "UIView"]), .textView)
        // An app's subclass, as Swift names it.
        XCTAssertEqual(ReactNativeRole.of(classNames: ["Shop.PriceText", "RCTParagraphComponentView"] + view), .paragraph)
        XCTAssertEqual(ReactNativeRole.of(classNames: ["UILabel", "UIView", "UIResponder", "NSObject"]), .none)
        XCTAssertEqual(ReactNativeRole.of(classNames: ["RCTUITextField", "UITextField", "UIControl", "UIView"]), .none)
        XCTAssertEqual(ReactNativeRole.of(classNames: []), .none)
    }

    func testReactNativesHostingViewsAreNotSwiftUIs() {
        let base = ["UIView", "UIResponder", "NSObject"]
        XCTAssertFalse(ReactNativeRole.isSwiftUIHost(classNames: ["RCTSurfaceHostingView"] + base))
        XCTAssertFalse(ReactNativeRole.isSwiftUIHost(
            classNames: ["RCTSurfaceHostingProxyRootView", "RCTSurfaceHostingView"] + base))
        XCTAssertFalse(ReactNativeRole.isSwiftUIHost(
            classNames: ["RCTFabricSurfaceHostingProxyRootView", "RCTSurfaceHostingProxyRootView", "RCTSurfaceHostingView"] + base))
        XCTAssertFalse(ReactNativeRole.isSwiftUIHost(classNames: ["RCTViewComponentView"] + base))
        XCTAssertTrue(ReactNativeRole.isSwiftUIHost(
            classNames: ["_TtGC7SwiftUI14_UIHostingViewV4Shop8HomeView_", "_UIHostingView"] + base))
        XCTAssertTrue(ReactNativeRole.isSwiftUIHost(classNames: ["SwiftUI.PlatformHostingView"] + base))
        // A SwiftUI host inside a React Native app keeps its text.
        XCTAssertTrue(ReactNativeRole.isSwiftUIHost(classNames: ["Shop.CardHostingView", "RCTViewComponentView"] + base))
    }

    // MARK: - Borders drawn as images

    /// A border image as React Native draws one: `size` pixels a side,
    /// transparent inside, each side `widths` pixels of `color`
    /// (premultiplied RGBA).
    private func borderImage(
        _ size: Int, top: Int, right: Int, bottom: Int, left: Int,
        color: [UInt8] = [255, 0, 0, 255], topColor: [UInt8]? = nil
    ) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                var paint: [UInt8]?
                if x < left || x >= size - right || y >= size - bottom { paint = color }
                if y < top { paint = topColor ?? color }
                if let paint = paint {
                    for c in 0..<4 { pixels[(y * size + x) * 4 + c] = paint[c] }
                }
            }
        }
        return pixels
    }

    func testAUniformBorderIsOneInsetShadow() throws {
        // One point of red at 3 pixels a point, with 8 point corners: 17 points a side.
        let pixels = borderImage(51, top: 3, right: 3, bottom: 3, left: 3)
        let contour = try XCTUnwrap(ReactNativeContour.read(rgba: pixels, width: 51, height: 51, scale: 3))
        XCTAssertEqual(contour.left, ReactNativeContour.Side(width: 1, color: WireframeColor(r: 1, g: 0, b: 0)))
        XCTAssertEqual(contour.top, contour.left)
        XCTAssertEqual(contour.right, contour.left)
        XCTAssertEqual(contour.bottom, contour.left)
        XCTAssertEqual(contour.shadows, ["inset 0 0 0 1px #ff0000"])
    }

    func testSidesThatDifferAreOneShadowEach() throws {
        let blue: [UInt8] = [0, 0, 255, 255]
        let pixels = borderImage(40, top: 4, right: 2, bottom: 0, left: 2, topColor: blue)
        let contour = try XCTUnwrap(ReactNativeContour.read(rgba: pixels, width: 40, height: 40, scale: 2))
        XCTAssertEqual(contour.top?.width, 2)
        XCTAssertEqual(contour.top?.color, WireframeColor(r: 0, g: 0, b: 1))
        XCTAssertEqual(contour.left?.width, 1)
        XCTAssertEqual(contour.right?.width, 1)
        XCTAssertNil(contour.bottom)
        XCTAssertEqual(contour.shadows, ["inset 0 2px 0 0 #0000ff", "inset -1px 0 0 0 #ff0000", "inset 1px 0 0 0 #ff0000"])
    }

    func testATranslucentBorderKeepsItsColorAndWidth() throws {
        // Half-transparent red, premultiplied.
        let pixels = borderImage(30, top: 2, right: 2, bottom: 2, left: 2, color: [128, 0, 0, 128])
        let contour = try XCTUnwrap(ReactNativeContour.read(rgba: pixels, width: 30, height: 30, scale: 2))
        XCTAssertEqual(contour.left?.width, 1)
        XCTAssertEqual(contour.left.map { WireframeCSS.color($0.color) }, "rgba(255,0,0,0.502)")
        XCTAssertEqual(contour.shadows, ["inset 0 0 0 1px rgba(255,0,0,0.502)"])
    }

    func testAHairlineCountsItsAntialiasedPixel() throws {
        // Half a point at 3 pixels a point: one pixel and a half.
        var pixels = borderImage(30, top: 1, right: 1, bottom: 1, left: 1, color: [0, 0, 0, 255])
        for i in 0..<30 {
            for (x, y) in [(1, i), (28, i), (i, 1), (i, 28)] where pixels[(y * 30 + x) * 4 + 3] == 0 {
                pixels[(y * 30 + x) * 4 + 3] = 128
            }
        }
        let contour = try XCTUnwrap(ReactNativeContour.read(rgba: pixels, width: 30, height: 30, scale: 3))
        XCTAssertEqual(contour.left?.width, 0.5)
        XCTAssertEqual(contour.top?.width, 0.5)
        XCTAssertEqual(contour.shadows, ["inset 0 0 0 0.5px #000000"])
    }

    func testAnImageWithoutABorderHasNoContour() {
        XCTAssertNil(ReactNativeContour.read(rgba: [UInt8](repeating: 0, count: 20 * 20 * 4), width: 20, height: 20, scale: 2))
        // What cannot be an image of that size, or is too large to read.
        XCTAssertNil(ReactNativeContour.read(rgba: [255, 0, 0, 255], width: 20, height: 20, scale: 2))
        XCTAssertNil(ReactNativeContour.read(rgba: [], width: 0, height: 0, scale: 2))
        XCTAssertNil(ReactNativeContour.read(rgba: [255, 0, 0, 255], width: 1, height: 1, scale: .nan))
        XCTAssertNil(ReactNativeContour.read(rgba: [], width: 100_000, height: 100_000, scale: 2))
        XCTAssertNil(ReactNativeContour.read(rgba: [], width: -1, height: 4, scale: 2))
        // One opaque pixel reads as a border all around, without a trap.
        XCTAssertNotNil(ReactNativeContour.read(rgba: [255, 0, 0, 255], width: 1, height: 1, scale: 1))
    }

    // MARK: - Corners of a mask path

    func testCornersThatDifferAreReadFromTheOutline() throws {
        // 200 x 100 with the top corners rounded by 12, as the ends of its arcs and lines.
        let outline: [(x: Double, y: Double)] = [(0, 12), (12, 0), (188, 0), (200, 12), (200, 100), (0, 100)]
        let corners = try XCTUnwrap(ReactNativeCorners.of(outline: outline))
        XCTAssertEqual(corners, ReactNativeCorners(topLeft: 12, topRight: 12, bottomRight: 0, bottomLeft: 0))
        XCTAssertEqual(corners.css, "border-radius:12px 12px 0px 0px;")
        XCTAssertFalse(corners.isSquare)

        let moved = outline.map { (x: $0.x + 30, y: $0.y - 7) }
        XCTAssertEqual(ReactNativeCorners.of(outline: moved), corners)

        let each: [(x: Double, y: Double)] = [(0, 4), (4, 0), (92, 0), (100, 8), (100, 34), (84, 50), (32, 50), (0, 18)]
        XCTAssertEqual(ReactNativeCorners.of(outline: each),
                       ReactNativeCorners(topLeft: 4, topRight: 8, bottomRight: 16, bottomLeft: 32))
    }

    func testARectangleIsSquareAndAnEllipseIsRound() throws {
        let rect = try XCTUnwrap(ReactNativeCorners.of(outline: [(0, 0), (80, 0), (80, 40), (0, 40)]))
        XCTAssertTrue(rect.isSquare)
        XCTAssertEqual(rect.css, "")
        let ellipse = try XCTUnwrap(ReactNativeCorners.of(outline: [(40, 0), (80, 20), (40, 40), (0, 20)]))
        XCTAssertEqual(ellipse, ReactNativeCorners(topLeft: 40, topRight: 40, bottomRight: 40, bottomLeft: 40))
    }

    func testWhatIsNoOutlineHasNoCorners() {
        XCTAssertNil(ReactNativeCorners.of(outline: []))
        XCTAssertNil(ReactNativeCorners.of(outline: [(1, 1)]))
        XCTAssertNil(ReactNativeCorners.of(outline: [(0, 0), (10, 0), (20, 0)]), "no height")
        XCTAssertNil(ReactNativeCorners.of(outline: [(0, 0), (.nan, 4), (8, 8)]))
        XCTAssertNil(ReactNativeCorners.of(outline: [(0, 0), (.infinity, 4), (8, 8)]))
    }
}
