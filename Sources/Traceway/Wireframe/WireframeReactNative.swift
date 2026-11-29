import Foundation

// React Native (the Fabric renderer, checked from 0.76 to 0.88) puts real
// UIViews on screen, but draws text, borders and non-uniform corners in ways
// a walk of UIKit properties does not see: `<Text>` is drawn in a
// `drawRect:`, a border that Core Animation cannot draw is an image in a
// sublayer's `contents`, corners that differ are a mask path. The wireframe knows
// React Native's views by the names of their classes, as it knows SwiftUI's,
// without importing it. This file holds the parts that need no UIKit; the
// converters are in `WireframeReactNativeCapture.swift`.

/// What a class is to React Native's renderer, from the names of the class
/// and its superclasses.
enum ReactNativeRole: Equatable {
    case none
    /// `RCTViewComponentView` or a subclass: the view of any component.
    case view
    /// `RCTParagraphComponentView`: a `<Text>`. Its string is its
    /// `attributedText`.
    case paragraph
    /// `RCTParagraphTextView`: the child a paragraph draws its text into.
    case paragraphDrawing
    /// `RCTUITextView`: the `UITextView` of a multiline `<TextInput>`, whose
    /// placeholder is a label among its subviews.
    case textView

    static func of(classNames names: [String]) -> ReactNativeRole {
        func has(_ part: String) -> Bool { names.contains { $0.contains(part) } }
        if has("RCTParagraphComponentView") { return .paragraph }
        if has("RCTParagraphTextView") { return .paragraphDrawing }
        if has("RCTUITextView") { return .textView }
        if has("RCTViewComponentView") { return .view }
        return .none
    }

    /// Whether a class with these names is a SwiftUI hosting view, whose
    /// text is read from its accessibility elements. React Native's
    /// `RCTSurfaceHostingView` and `RCTSurfaceHostingProxyRootView` hold
    /// ordinary views and are not.
    static func isSwiftUIHost(classNames names: [String]) -> Bool {
        names.contains { $0.contains("HostingView") && !$0.hasPrefix("RCT") }
    }
}

/// A border as React Native draws it when Core Animation cannot (a border
/// behind the content, sides that differ, corners that differ): an image in
/// the `contents` of a sublayer, transparent inside. The widths and colors
/// of its four sides are read back from that image.
struct ReactNativeContour: Equatable {
    struct Side: Equatable {
        /// In points.
        var width: Double
        var color: WireframeColor
    }

    var top: Side?
    var right: Side?
    var bottom: Side?
    var left: Side?

    /// The largest image read, per side, in pixels.
    static let maxPixels = 512

    /// The sides of a border image: 8-bit RGBA pixels with premultiplied
    /// alpha, rows top to bottom, `scale` pixels per point. Each side is
    /// read along the middle row or column, from the edge inwards up to the
    /// first transparent pixel: its width is the coverage of that run, its
    /// color that of the most opaque pixel. Nil when the image shows no
    /// border there (a dashed border's gap, an empty image).
    static func read(rgba: [UInt8], width: Int, height: Int, scale: Double) -> ReactNativeContour? {
        guard width > 0, height > 0, width <= maxPixels, height <= maxPixels, scale.isFinite, scale > 0,
              rgba.count >= width * height * 4
        else { return nil }
        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let at = (y * width + x) * 4
            return (Int(rgba[at]), Int(rgba[at + 1]), Int(rgba[at + 2]), Int(rgba[at + 3]))
        }
        func side(_ count: Int, _ at: (Int) -> (r: Int, g: Int, b: Int, a: Int)) -> Side? {
            var coverage = 0
            var peak = (r: 0, g: 0, b: 0, a: 0)
            for i in 0..<count {
                let p = at(i)
                if p.a < 8 { break }
                coverage += p.a
                if p.a > peak.a { peak = p }
            }
            guard peak.a > 0 else { return nil }
            let alpha = Double(peak.a)
            let points = (Double(coverage) / alpha / scale * 100).rounded() / 100
            guard points > 0 else { return nil }
            return Side(
                width: points,
                color: WireframeColor(
                    r: min(Double(peak.r) / alpha, 1), g: min(Double(peak.g) / alpha, 1),
                    b: min(Double(peak.b) / alpha, 1), a: alpha / 255
                )
            )
        }
        let midX = width / 2, midY = height / 2
        // Up to the middle: past it is the opposite side.
        let across = max(1, width / 2), down = max(1, height / 2)
        let contour = ReactNativeContour(
            top: side(down) { pixel(midX, $0) },
            right: side(across) { pixel(width - 1 - $0, midY) },
            bottom: side(down) { pixel(midX, height - 1 - $0) },
            left: side(across) { pixel($0, midY) }
        )
        return contour.isEmpty ? nil : contour
    }

    var isEmpty: Bool { top == nil && right == nil && bottom == nil && left == nil }

    /// The border as inset box shadows, the way the wireframe draws every
    /// border: one when the four sides are the same, else one per side.
    var shadows: [String] {
        if let top = top, let right = right, let bottom = bottom, let left = left,
           [right, bottom, left].allSatisfy({ $0.sameLook(as: top) }) {
            return WireframeCSS.insetBorder(width: top.width, color: top.color).map { [$0] } ?? []
        }
        let sides: [(Side?, Double, Double)] = [(top, 0, 1), (right, -1, 0), (bottom, 0, -1), (left, 1, 0)]
        return sides.compactMap { side, dx, dy in
            side.flatMap { WireframeCSS.insetSide(width: $0.width, color: $0.color, dx: dx, dy: dy) }
        }
    }
}

private extension ReactNativeContour.Side {
    /// The same width within a twentieth of a point and the same color in
    /// CSS.
    func sameLook(as other: ReactNativeContour.Side) -> Bool {
        abs(width - other.width) <= 0.05 && WireframeCSS.color(color) == WireframeCSS.color(other.color)
    }
}

/// The corners of a rounded rectangle, in points.
struct ReactNativeCorners: Equatable {
    var topLeft: Double
    var topRight: Double
    var bottomRight: Double
    var bottomLeft: Double

    /// The corner radii of a rounded rectangle from the points its outline
    /// goes through (the ends of its lines and curves): on the top and
    /// bottom edges the outline is straight between the corners, so the
    /// first and last point on each edge are where its corners end. Nil for
    /// an outline that does not touch both edges.
    static func of(outline points: [(x: Double, y: Double)]) -> ReactNativeCorners? {
        guard points.count >= 2, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let minX = points.map({ $0.x }).min(), let maxX = points.map({ $0.x }).max(),
              let minY = points.map({ $0.y }).min(), let maxY = points.map({ $0.y }).max(),
              maxX - minX > 0, maxY - minY > 0
        else { return nil }
        let near = 0.01
        let top = points.filter { $0.y - minY <= near }.map { $0.x }
        let bottom = points.filter { maxY - $0.y <= near }.map { $0.x }
        guard let topStart = top.min(), let topEnd = top.max(),
              let bottomStart = bottom.min(), let bottomEnd = bottom.max()
        else { return nil }
        let limit = min(maxX - minX, maxY - minY)
        func radius(_ value: Double) -> Double { min(max(value, 0), limit) }
        return ReactNativeCorners(
            topLeft: radius(topStart - minX), topRight: radius(maxX - topEnd),
            bottomRight: radius(maxX - bottomEnd), bottomLeft: radius(bottomStart - minX)
        )
    }

    var isSquare: Bool { topLeft < 0.05 && topRight < 0.05 && bottomRight < 0.05 && bottomLeft < 0.05 }

    var css: String {
        WireframeCSS.radius(topLeft: topLeft, topRight: topRight, bottomRight: bottomRight, bottomLeft: bottomLeft)
    }
}
