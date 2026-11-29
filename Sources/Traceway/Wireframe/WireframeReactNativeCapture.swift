#if canImport(UIKit)
import UIKit
import QuartzCore

/// The sublayers React Native adds to a view for what its own layer cannot
/// paint, told apart by how `RCTViewComponentView` sets them up.
enum ReactNativeLayer {
    /// A border or outline drawn into `contents`.
    case contour
    /// The background color under a mask of corners that differ.
    case background
    /// A `brightness` filter: a gray multiplied over the view.
    case filter
    /// A `boxShadow`: a layer that is only its shadow.
    case shadow
}

// React Native's views in the wireframe. Everything here is read from
// properties UIKit and Core Animation hold; React Native's own values are
// only asked for through selectors the object answers (`attributedText`,
// `drawingFrame`), since key-value coding raises for a key that is not
// there. What cannot be read leaves the view as the walk shows any other.
extension WireframeCapture {
    private static let attributedTextSelector = NSSelectorFromString("attributedText")
    private static let drawingFrameSelector = NSSelectorFromString("drawingFrame")
    /// `BACKGROUND_COLOR_ZPOSITION` of `RCTViewComponentView.mm`.
    private static let reactBackgroundZPosition: CGFloat = -1024

    // MARK: - Text

    /// The string of a `<Text>` (`RCTParagraphComponentView.attributedText`,
    /// "for external introspection and debug tools"). The outer nil: this
    /// view does not offer it; the inner: it has no text yet.
    static func reactAttributedText(of view: UIView) -> NSAttributedString?? {
        guard view.responds(to: attributedTextSelector) else { return nil }
        return .some(view.value(forKey: "attributedText") as? NSAttributedString)
    }

    /// A `<Text>`: its box as any view's, and its string as text nodes in
    /// the fonts, colors and alignment of its attributes. The child it
    /// draws into is left out. False when the string cannot be read: the
    /// view is then walked like any other.
    func reactParagraph(
        _ view: UIView, _ layer: CALayer, _ p: Placed, _ s: Scope, _ info: ClassInfo, _ out: inout [VNode]
    ) -> Bool {
        guard let read = WireframeCapture.reactAttributedText(of: view) else { return false }
        var scope = s
        scope.reactTextRead = true
        // A paragraph that draws its text itself, without the child: no
        // dashed outline for a drawing whose text is shown.
        var plain = info
        if plain.kind == .customDraw { plain.kind = .plain }
        group(view, layer, p, scope, plain, &out) { children, inner in
            if let text = read { self.reactText(text, view, inner, &children) }
        }
        return true
    }

    /// Where a paragraph draws its text, in its own coordinates: its
    /// drawing child's `drawingFrame` (the box inside padding and border,
    /// 0.87 and later), else its bounds.
    private func reactTextFrame(_ view: UIView) -> CGRect {
        var candidates = view.subviews
        // With `overflow: hidden` and a box shadow the subviews are in a
        // container view of their own.
        for subview in view.subviews where candidates.count < 16 { candidates += subview.subviews.prefix(4) }
        for child in candidates where ClassInfo.of(child).react == .paragraphDrawing {
            guard child.responds(to: WireframeCapture.drawingFrameSelector),
                  let value = child.value(forKey: "drawingFrame") as? NSValue
            else { break }
            let frame = value.cgRectValue.offsetBy(dx: child.frame.minX, dy: child.frame.minY)
            if frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
               frame.width > 0, frame.height > 0 {
                return frame
            }
            break
        }
        return view.bounds
    }

    private func reactText(_ text: NSAttributedString, _ view: UIView, _ s: Scope, _ out: inout [VNode]) {
        var attributed = WireframeCSS.capped(text) ?? text
        // An inline view's place in the string: the view itself is walked.
        if attributed.string.contains("\u{FFFC}") {
            let mutable = NSMutableAttributedString(attributedString: attributed)
            _ = mutable.mutableString.replaceOccurrences(
                of: "\u{FFFC}", with: "", options: [], range: NSRange(location: 0, length: mutable.length)
            )
            attributed = mutable
        }
        let raw = attributed.string
        guard !raw.isEmpty, attributed.length > 0 else { return }
        let frame = reactTextFrame(view)
        let width = Double(frame.width), height = Double(frame.height)
        let node = s.transform.translated(Double(frame.minX), Double(frame.minY))
        let box = node.boundingBox(width: width, height: height)
        guard let visible = shown(raw, box, s) else { return }

        let traits = view.traitCollection
        let base = attributed.attributes(at: 0, effectiveRange: nil)
        let font = base[.font] as? UIFont ?? UIFont.systemFont(ofSize: 14)
        let color = (base[.foregroundColor] as? UIColor).flatMap { WireframeCapture.color($0, traits) } ?? .black
        var style = wireframeGeometry(origin: s.origin, transform: node, width: width, height: height)
            + WireframeCapture.fontCss(font, color: color)
        if let kern = base[.kern] as? NSNumber, kern.doubleValue != 0, kern.doubleValue.isFinite {
            style += "letter-spacing:\(WireframeCSS.px(kern.doubleValue));"
        }
        let paragraph = base[.paragraphStyle] as? NSParagraphStyle
        var lineHeight = Double(font.lineHeight)
        if let paragraph = paragraph {
            if paragraph.lineHeightMultiple > 0 { lineHeight *= Double(paragraph.lineHeightMultiple) }
            lineHeight = max(lineHeight, Double(paragraph.minimumLineHeight))
            if paragraph.maximumLineHeight > 0 { lineHeight = min(lineHeight, Double(paragraph.maximumLineHeight)) }
            lineHeight += Double(paragraph.lineSpacing)
        }
        let direction = paragraph?.baseWritingDirection ?? .natural
        let rtl = direction == .rightToLeft
            || (direction == .natural && view.effectiveUserInterfaceLayoutDirection == .rightToLeft)
        let align = WireframeCapture.align(paragraph?.alignment ?? .natural, rtl: rtl)
        if rtl { style += "direction:rtl;" }
        style += "line-height:\(WireframeCSS.px(lineHeight));"
        let cls: String
        if height < lineHeight * 1.6, !raw.contains("\n") {
            // One line stays one line: the browser's font is a little wider
            // and would wrap its last word.
            style += WireframeCapture.justify(align, rtl: rtl)
            cls = "t n"
        } else {
            if align != "left" || rtl { style += "text-align:\(align);" }
            cls = "t"
        }
        let content = runs(attributed, font: font, color: color, traits: traits, owner: view,
                           masked: privacy(box, s) == .mask)
        let children: [VNode]
        switch content {
        case .spans(let spans)?:
            children = spans
        case .uniform(let css)?:
            style += css
            children = [textNode(id(view, 6), visible)]
        case nil:
            children = [textNode(id(view, 6), visible)]
        }
        out.append(element(id(view, 5), style, children, cls: cls))
    }

    /// The placeholder of a multiline `<TextInput>`: `RCTUITextView` shows
    /// it in a label of its own, which it hides while there is text.
    func reactPlaceholder(_ view: UITextView, _ p: Placed, _ s: Scope, _ out: inout [VNode]) {
        var inner = s.entering(p, view.layer)
        inner.origin = p.node
        inner.clip = s.clip.intersection(p.box)
        for subview in view.subviews where subview is UILabel && !subview.isHidden {
            visit(subview, inner, &out)
        }
    }

    // MARK: - Layers

    /// Which of React Native's extra layers a sublayer of one of its views
    /// is, or nil for any other layer. Its layers are plain `CALayer`s that
    /// no view owns.
    static func reactLayerKind(_ layer: CALayer) -> ReactNativeLayer? {
        guard type(of: layer) == CALayer.self, layer.delegate == nil else { return nil }
        if layer.contents != nil {
            // `borderLayer.magnificationFilter = kCAFilterNearest`
            return layer.magnificationFilter == .nearest ? .contour : nil
        }
        if let filter = layer.compositingFilter as? String, filter == "multiplyBlendMode" { return .filter }
        guard layer.mask is CAShapeLayer else { return nil }
        if layer.shadowPath != nil, layer.shadowOpacity > 0 { return .shadow }
        if layer.zPosition == reactBackgroundZPosition, layer.backgroundColor != nil { return .background }
        return nil
    }

    /// The corners of a rounded rectangle path React Native made (a mask of
    /// corners that differ), from the ends of its lines and curves.
    static func reactCorners(of path: CGPath?) -> ReactNativeCorners? {
        guard let path = path else { return nil }
        var points: [(x: Double, y: Double)] = []
        path.applyWithBlock { element in
            let count: Int
            switch element.pointee.type {
            case .moveToPoint, .addLineToPoint: count = 1
            case .addQuadCurveToPoint: count = 2
            case .addCurveToPoint: count = 3
            default: count = 0
            }
            guard count > 0, points.count < 256 else { return }
            let end = element.pointee.points[count - 1]
            points.append((Double(end.x), Double(end.y)))
        }
        return ReactNativeCorners.of(outline: points)
    }

    static func reactCorners(ofMask mask: CALayer?) -> ReactNativeCorners? {
        guard let shape = mask as? CAShapeLayer else { return nil }
        return reactCorners(of: shape.path)
    }

    /// The `border-radius` of the shape a React Native view paints: its
    /// layer's corner radius when Core Animation draws its border, else
    /// that of its background layer, or of that layer's mask.
    private func reactRadius(_ view: UIView, _ p: Placed) -> String {
        let limit = min(p.width, p.height) / 2
        if view.layer.cornerRadius > 0 { return WireframeCSS.radius(min(Double(view.layer.cornerRadius), limit)) }
        for sublayer in view.layer.sublayers ?? []
        where sublayer.zPosition == WireframeCapture.reactBackgroundZPosition && sublayer.delegate == nil {
            if sublayer.cornerRadius > 0 { return WireframeCSS.radius(min(Double(sublayer.cornerRadius), limit)) }
            if let corners = WireframeCapture.reactCorners(ofMask: sublayer.mask), !corners.isSquare { return corners.css }
        }
        return ""
    }

    /// The node of one of React Native's extra layers, placed at `p`; nil
    /// when it shows nothing that can be told.
    func reactLayerNode(
        _ kind: ReactNativeLayer, _ model: CALayer, _ layer: CALayer, _ p: Placed, _ s: Scope, in view: UIView
    ) -> VNode? {
        let place = geometry(s, p)
        switch kind {
        case .contour:
            guard let contour = reactContour(model, layer), !contour.shadows.isEmpty else { return nil }
            return element(id(model), place + reactRadius(view, p) + WireframeCSS.shadow(contour.shadows), [])
        case .background:
            let fill = WireframeCSS.fill(WireframeCapture.color(layer.backgroundColor))
            guard !fill.isEmpty else { return nil }
            return element(id(model), place + fill + (WireframeCapture.reactCorners(ofMask: model.mask)?.css ?? ""), [])
        case .filter:
            let fill = WireframeCSS.fill(WireframeCapture.color(layer.backgroundColor))
            guard !fill.isEmpty else { return nil }
            return element(id(model), place + fill + reactRadius(view, p) + "mix-blend-mode:multiply;", [])
        case .shadow:
            guard let cg = WireframeCapture.color(layer.shadowColor) else { return nil }
            let color = cg.withAlpha(cg.a * Double(layer.shadowOpacity))
            let blur = Double(layer.shadowRadius) * 2
            let shadow: String?
            if (model.mask as? CAShapeLayer)?.fillRule == .evenOdd, let path = model.shadowPath {
                // An outer shadow: the path is the box, spread and moved.
                let cast = path.boundingBoxOfPath
                guard !cast.isNull, cast.width.isFinite, cast.height.isFinite else { return nil }
                shadow = WireframeCSS.boxShadow(
                    dx: Double(cast.midX) - p.boundsX - p.width / 2, dy: Double(cast.midY) - p.boundsY - p.height / 2,
                    blur: blur, spread: (Double(cast.width) - p.width) / 2, color: color
                )
            } else {
                shadow = WireframeCSS.boxShadow(dx: 0, dy: 0, blur: blur, color: color).map { "inset " + $0 }
            }
            guard let css = shadow else { return nil }
            return element(id(model), place + reactRadius(view, p) + "box-shadow:\(css);", [])
        }
    }

    /// The sides of the border a layer holds as an image, read once per
    /// image.
    private func reactContour(_ model: CALayer, _ layer: CALayer) -> ReactNativeContour? {
        guard let contents = layer.contents else { return nil }
        let ref = contents as AnyObject
        guard CFGetTypeID(ref) == CGImage.typeID else { return nil }
        let key = ObjectIdentifier(model)
        if let known = reactContours[key], known.image === ref { return known.contour }
        let image = ref as! CGImage // CF bridging: CFGetTypeID checked above
        let contour = WireframeCapture.readContour(image, scale: max(Double(layer.contentsScale), 1))
        if reactContours.count >= 500 { reactContours.removeAll() }
        reactContours[key] = (ref, contour)
        return contour
    }

    /// Draws a border image React Native made (never the screen) into a
    /// bitmap of at most 512 pixels a side and reads its four sides.
    private static func readContour(_ image: CGImage, scale: Double) -> ReactNativeContour? {
        let longest = max(image.width, image.height)
        guard image.width > 0, image.height > 0, longest <= 8192,
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let factor = min(1, Double(ReactNativeContour.maxPixels) / Double(longest))
        let width = max(1, Int((Double(image.width) * factor).rounded(.down)))
        let height = max(1, Int((Double(image.height) * factor).rounded(.down)))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return ReactNativeContour.read(rgba: pixels, width: width, height: height, scale: scale * factor)
    }
}
#endif
