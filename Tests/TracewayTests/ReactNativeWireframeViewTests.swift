#if canImport(UIKit)
import UIKit
import XCTest
@testable import Traceway

// Stand-ins for the views of React Native's Fabric renderer, with the class
// names, properties and layers of the real ones (0.76 to 0.88): the
// wireframe knows them by name, without React Native.

/// `RCTViewComponentView`: the view of every component.
@objc(RCTViewComponentView)
private class FabricView: UIView {}

/// `RCTParagraphTextView` as 0.87 and later have it: the child a `<Text>`
/// draws into, with the frame the text is drawn in.
@objc(RCTParagraphTextView)
private final class FabricParagraphTextView: UIView {
    @objc var drawingFrame: CGRect = .zero

    override func draw(_ rect: CGRect) {
        UIColor.black.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

/// The same child as 0.76 to 0.86 have it, without `drawingFrame`.
@objc(RCTParagraphTextViewWithoutFrame)
private final class FabricOldParagraphTextView: UIView {
    override func draw(_ rect: CGRect) {
        UIColor.black.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

/// `RCTParagraphComponentView`: a `<Text>`.
@objc(RCTParagraphComponentView)
private final class FabricParagraph: FabricView {
    @objc var attributedText: NSAttributedString?
    let textView: UIView

    init(frame: CGRect, text: NSAttributedString?, oldTextView: Bool = false) {
        textView = oldTextView ? FabricOldParagraphTextView() : FabricParagraphTextView()
        super.init(frame: frame)
        attributedText = text
        isOpaque = false
        textView.backgroundColor = .clear
        textView.frame = bounds
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// A paragraph of a React Native this SDK does not know: no `attributedText`.
@objc(RCTParagraphComponentViewOpaque)
private final class FabricOpaqueParagraph: FabricView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        let textView = FabricOldParagraphTextView(frame: bounds)
        textView.backgroundColor = .clear
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

@objc(RCTSurfaceHostingView)
private class FabricSurfaceHostingView: UIView {}

@objc(RCTSurfaceHostingProxyRootView)
private final class FabricRootView: FabricSurfaceHostingView {}

/// `RCTUITextView`: the text view of a multiline `<TextInput>`, with its
/// placeholder label.
@objc(RCTUITextView)
private final class FabricTextView: UITextView {
    let placeholderView = UILabel()

    func setPlaceholder(_ text: String) {
        placeholderView.numberOfLines = 0
        placeholderView.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor(red: 0, green: 0, blue: 1, alpha: 1),
        ])
        placeholderView.frame = bounds.inset(by: textContainerInset)
        addSubview(placeholderView)
    }
}

/// React Native's views in the wireframe (the Simulator): text read from a
/// paragraph, borders and corners read from its extra layers, the surface's
/// hosting view walked as views, the multiline placeholder.
final class ReactNativeWireframeViewTests: WireframeViewTestCase {
    private let red = UIColor(red: 1, green: 0, blue: 0, alpha: 1)
    private let blue = UIColor(red: 0, green: 0, blue: 1, alpha: 1)
    private let green = UIColor(red: 0, green: 1, blue: 0, alpha: 1)

    private func text(_ string: String, size: CGFloat = 16, color: UIColor? = nil,
                      paragraph: NSParagraphStyle? = nil) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: size), .foregroundColor: color ?? red,
        ]
        if let paragraph = paragraph { attributes[.paragraphStyle] = paragraph }
        return NSAttributedString(string: string, attributes: attributes)
    }

    private func dashed(_ screen: VNode) -> [VNode] {
        allNodes(screen).filter { classes($0).contains("cp") }
    }

    // MARK: - Text

    func testATextIsItsStringAndNotADashedBox() throws {
        let paragraph = FabricParagraph(frame: CGRect(x: 20, y: 100, width: 200, height: 20), text: text("Hello Fabric"))
        XCTAssertEqual(ClassInfo.of(paragraph).react, .paragraph)
        XCTAssertEqual(ClassInfo.of(paragraph.textView).react, .paragraphDrawing)
        XCTAssertEqual(ClassInfo.of(paragraph.textView).kind, .customDraw)
        show(paragraph)
        let s = try screen()
        let node = try self.node("Hello Fabric", in: s)
        assertPlaced(node, in: s, like: paragraph)
        XCTAssertEqual(classes(node), ["t", "n"])
        XCTAssertEqual(styleMap(node)["font-size"], "16px")
        XCTAssertEqual(styleMap(node)["color"], "#ff0000")
        XCTAssertTrue(dashed(s).isEmpty, "the child the text is drawn into is left out")
        XCTAssertEqual(allTexts(s), ["Hello Fabric"])
    }

    func testRunsOfATextAreSpans() throws {
        let string = NSMutableAttributedString(attributedString: text("Total: "))
        // (`boldSystemFont` is the semibold face, weight 600.)
        string.append(NSAttributedString(string: "42", attributes: [
            .font: UIFont.systemFont(ofSize: 16, weight: .bold), .foregroundColor: blue,
        ]))
        let paragraph = FabricParagraph(frame: CGRect(x: 20, y: 100, width: 200, height: 20), text: string)
        show(paragraph)
        let s = try screen()
        let bold = try node("42", in: s)
        XCTAssertEqual(bold.tag, "span")
        XCTAssertEqual(styleMap(bold)["color"], "#0000ff")
        XCTAssertEqual(styleMap(bold)["font-weight"], "700")
        XCTAssertEqual(try node("Total: ", in: s).tag, "span")
        XCTAssertTrue(dashed(s).isEmpty)
    }

    func testATextOfSeveralLinesWrapsWithItsAlignmentAndLineHeight() throws {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.minimumLineHeight = 24
        style.maximumLineHeight = 24
        let paragraph = FabricParagraph(
            frame: CGRect(x: 20, y: 100, width: 120, height: 72),
            text: text("A longer text that takes three lines", paragraph: style)
        )
        show(paragraph)
        let s = try screen()
        let node = try self.node("A longer text that takes three lines", in: s)
        XCTAssertEqual(classes(node), ["t"])
        XCTAssertEqual(styleMap(node)["text-align"], "center")
        XCTAssertEqual(styleMap(node)["line-height"], "24px")
        assertPlaced(node, in: s, like: paragraph)
    }

    /// From 0.87 the paragraph tells where the text is inside padding and
    /// border; before, the text takes the paragraph's box.
    func testTheTextIsPlacedInsideThePaddingWhenTheParagraphTellsIt() throws {
        let padded = FabricParagraph(frame: CGRect(x: 20, y: 100, width: 200, height: 40), text: text("Padded"))
        (padded.textView as? FabricParagraphTextView)?.drawingFrame = CGRect(x: 10, y: 8, width: 180, height: 24)
        let old = FabricParagraph(frame: CGRect(x: 20, y: 200, width: 200, height: 40), text: text("Old"), oldTextView: true)
        XCTAssertEqual(ClassInfo.of(old.textView).react, .paragraphDrawing)
        show(padded, old)
        let s = try screen()
        let box = try XCTUnwrap(screenBox(s, try node("Padded", in: s)))
        XCTAssertEqual(Double(box.minX), 30, accuracy: 0.11)
        XCTAssertEqual(Double(box.minY), 108, accuracy: 0.11)
        XCTAssertEqual(Double(box.width), 180, accuracy: 0.11)
        XCTAssertEqual(Double(box.height), 24, accuracy: 0.11)
        assertPlaced(try node("Old", in: s), in: s, like: old)
        XCTAssertTrue(dashed(s).isEmpty)
    }

    /// A paragraph with a background and a uniform radius, as Core
    /// Animation draws them: the box, with the text inside.
    func testATextWithABackgroundKeepsItsBox() throws {
        let chip = FabricParagraph(frame: CGRect(x: 20, y: 100, width: 80, height: 28), text: text("New"))
        chip.layer.backgroundColor = green.cgColor
        chip.layer.cornerRadius = 14
        show(chip)
        let s = try screen()
        let label = try node("New", in: s)
        let box = try XCTUnwrap(ancestry(s, label)?.dropLast().last)
        XCTAssertEqual(styleMap(box)["background-color"], "#00ff00")
        XCTAssertEqual(styleMap(box)["border-radius"], "14px")
        assertPlaced(box, in: s, like: chip)
    }

    func testMaskMarkersFromATestIDMaskAText() throws {
        let masked = FabricParagraph(frame: CGRect(x: 20, y: 100, width: 200, height: 20), text: text("Card 4242"))
        masked.accessibilityIdentifier = "traceway-mask"
        let blank = FabricParagraph(frame: CGRect(x: 20, y: 140, width: 200, height: 20), text: text("Secret"))
        blank.accessibilityIdentifier = "traceway-blank"
        let inside = FabricParagraph(frame: CGRect(x: 0, y: 0, width: 200, height: 20), text: text("Inside"))
        let wrapper = FabricView(frame: CGRect(x: 20, y: 180, width: 200, height: 20))
        wrapper.accessibilityIdentifier = "traceway-mask"
        wrapper.addSubview(inside)
        show(masked, blank, wrapper)
        let s = try screen()
        XCTAssertEqual(Set(allTexts(s)), ["**** ****", "******"])
        XCTAssertTrue(dashed(s).isEmpty)
    }

    func testAParagraphWithoutAStringShowsNothing() throws {
        let empty = FabricParagraph(frame: CGRect(x: 20, y: 100, width: 200, height: 20), text: nil)
        show(empty)
        let s = try screen()
        XCTAssertTrue(allTexts(s).isEmpty)
        XCTAssertTrue(dashed(s).isEmpty)
    }

    /// What cannot be read stays what the walk makes of any view that draws
    /// itself: a dashed outline, and no trap.
    func testAParagraphThatDoesNotOfferItsStringStaysADrawing() throws {
        let opaque = FabricOpaqueParagraph(frame: CGRect(x: 20, y: 100, width: 200, height: 20))
        XCTAssertEqual(ClassInfo.of(opaque).react, .paragraph)
        if case .some = WireframeCapture.reactAttributedText(of: opaque) { XCTFail("it has no attributedText") }
        show(opaque)
        let s = try screen()
        XCTAssertEqual(dashed(s).count, 1)
        XCTAssertTrue(allTexts(s).isEmpty)
    }

    func testATapOnATextNamesItsStringAndTheTestIDAboveIt() throws {
        let label = FabricParagraph(frame: CGRect(x: 0, y: 0, width: 120, height: 20), text: text("Pay now"))
        let button = FabricView(frame: CGRect(x: 20, y: 100, width: 120, height: 20))
        button.accessibilityIdentifier = "pay"
        button.addSubview(label)
        show(button)
        let target = try XCTUnwrap(describeTap(UIViewPath(leaf: label.textView)))
        XCTAssertEqual(target.text, "Pay now")
        XCTAssertEqual(target.id, "pay")

        button.accessibilityIdentifier = "traceway-mask"
        let masked = try XCTUnwrap(describeTap(UIViewPath(leaf: label.textView)))
        XCTAssertNil(masked.text)
        XCTAssertNil(masked.id)
    }

    // MARK: - Hosting view

    func testTheSurfaceHostingViewIsWalkedAsViews() throws {
        let root = FabricRootView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        XCTAssertEqual(ClassInfo.of(root).kind, .plain)
        XCTAssertEqual(ClassInfo.of(FabricSurfaceHostingView()).kind, .plain)
        let title = label("Native label", CGRect(x: 20, y: 100, width: 200, height: 24))
        root.addSubview(title)
        show(root)
        let s = try screen()
        assertPlaced(try node("Native label", in: s), in: s, like: title)
        XCTAssertTrue(capture.textCache.isEmpty, "no accessibility walk for a hosting view that is not SwiftUI's")
    }

    // MARK: - Boxes

    /// A border image as React Native makes it: stretchable, `inset` points
    /// of cap on each side, transparent inside.
    private func borderImage(width: CGFloat, radius: CGFloat, color: UIColor) -> (image: UIImage, inset: CGFloat) {
        let inset = max(width, radius)
        let side = inset * 2 + 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            color.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: side, height: width))
            UIRectFill(CGRect(x: 0, y: side - width, width: side, height: width))
            UIRectFill(CGRect(x: 0, y: 0, width: width, height: side))
            UIRectFill(CGRect(x: side - width, y: 0, width: width, height: side))
        }
        return (image, inset)
    }

    /// The layers `RCTViewComponentView` adds when Core Animation cannot
    /// draw the border (a border behind the content): the background color
    /// in a layer at `zPosition` -1024, the border as an image above it.
    private func addBorderLayers(to view: UIView, background: UIColor, border: UIColor, width: CGFloat, radius: CGFloat) {
        let backgroundLayer = CALayer()
        backgroundLayer.zPosition = -1024
        backgroundLayer.frame = view.bounds
        backgroundLayer.cornerRadius = radius
        backgroundLayer.backgroundColor = background.cgColor
        view.layer.addSublayer(backgroundLayer)
        let drawn = borderImage(width: width, radius: radius, color: border)
        let borderLayer = CALayer()
        borderLayer.zPosition = -1023
        borderLayer.frame = view.bounds
        borderLayer.magnificationFilter = .nearest
        borderLayer.contents = drawn.image.cgImage
        borderLayer.contentsScale = drawn.image.scale
        let side = drawn.inset * 2 + 1
        borderLayer.contentsCenter = CGRect(x: drawn.inset / side, y: drawn.inset / side, width: 1 / side, height: 1 / side)
        view.layer.addSublayer(borderLayer)
    }

    func testABorderDrawnAsAnImageIsABorderInItsColorAndWidth() throws {
        let card = FabricView(frame: CGRect(x: 20, y: 100, width: 160, height: 80))
        addBorderLayers(to: card, background: green, border: blue, width: 2, radius: 8)
        let title = FabricParagraph(frame: CGRect(x: 10, y: 10, width: 100, height: 20), text: text("Card"))
        card.addSubview(title)
        show(card)
        let s = try screen()
        let fill = try XCTUnwrap(allNodes(s).first { styleMap($0)["background-color"] == "#00ff00" })
        assertPlaced(fill, in: s, like: card)
        XCTAssertEqual(styleMap(fill)["border-radius"], "8px")
        let border = try XCTUnwrap(allNodes(s).first { styleMap($0)["box-shadow"]?.contains("inset") == true })
        XCTAssertEqual(styleMap(border)["box-shadow"], "inset 0 0 0 2px #0000ff")
        XCTAssertEqual(styleMap(border)["border-radius"], "8px")
        assertPlaced(border, in: s, like: card)
        // Painted under the content, in React Native's order.
        let order = allNodes(s).map { $0.id }
        let content = try node("Card", in: s)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: fill.id)), try XCTUnwrap(order.firstIndex(of: border.id)))
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: border.id)), try XCTUnwrap(order.firstIndex(of: content.id)))
        // The same image is read once.
        XCTAssertEqual(capture.reactContours.count, 1)
        _ = try screen()
        XCTAssertEqual(capture.reactContours.count, 1)
    }

    /// The same layers on a view that is not React Native's are walked as
    /// before: a layer that is only an image shows nothing.
    func testTheSameLayersOutsideReactNativeAreLeftAsTheyWere() throws {
        let plain = UIView(frame: CGRect(x: 20, y: 100, width: 160, height: 80))
        addBorderLayers(to: plain, background: green, border: blue, width: 2, radius: 8)
        show(plain)
        let s = try screen()
        XCTAssertNotNil(allNodes(s).first { styleMap($0)["background-color"] == "#00ff00" })
        XCTAssertNil(allNodes(s).first { styleMap($0)["box-shadow"]?.contains("inset") == true })
        XCTAssertTrue(capture.reactContours.isEmpty)
    }

    /// A rounded rectangle path as `RCTPathCreateWithRoundedRect` builds it,
    /// with arcs: the top corners rounded by `radius`.
    private func topRounded(_ size: CGSize, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: radius, y: radius), radius: radius,
                    startAngle: .pi, endAngle: 3 * .pi / 2, clockwise: false)
        path.addArc(center: CGPoint(x: size.width - radius, y: radius), radius: radius,
                    startAngle: 3 * .pi / 2, endAngle: 2 * .pi, clockwise: false)
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.addLine(to: CGPoint(x: 0, y: size.height))
        path.closeSubpath()
        return path
    }

    func testCornersThatDifferComeFromTheMaskPath() throws {
        let sheet = FabricView(frame: CGRect(x: 20, y: 100, width: 200, height: 100))
        let path = topRounded(sheet.bounds.size, radius: 12)
        XCTAssertEqual(WireframeCapture.reactCorners(of: path)?.css, "border-radius:12px 12px 0px 0px;")
        let backgroundLayer = CALayer()
        backgroundLayer.zPosition = -1024
        backgroundLayer.frame = sheet.bounds
        backgroundLayer.backgroundColor = green.cgColor
        let mask = CAShapeLayer()
        mask.path = path
        backgroundLayer.mask = mask
        sheet.layer.addSublayer(backgroundLayer)

        // `overflow: hidden` with such corners: a mask on the view itself.
        let clipped = FabricView(frame: CGRect(x: 20, y: 240, width: 200, height: 100))
        clipped.clipsToBounds = true
        clipped.layer.backgroundColor = red.cgColor
        let clip = CAShapeLayer()
        clip.path = path
        clipped.layer.mask = clip
        show(sheet, clipped)
        let s = try screen()
        let fill = try XCTUnwrap(allNodes(s).first { styleMap($0)["background-color"] == "#00ff00" })
        XCTAssertEqual(styleMap(fill)["border-radius"], "12px 12px 0px 0px")
        assertPlaced(fill, in: s, like: sheet)
        let box = try XCTUnwrap(allNodes(s).first { styleMap($0)["background-color"] == "#ff0000" })
        XCTAssertEqual(styleMap(box)["border-radius"], "12px 12px 0px 0px")
        XCTAssertEqual(styleMap(box)["overflow"], "hidden")
    }

    func testABrightnessFilterIsMultipliedNotPaintedOver() throws {
        let dimmed = FabricView(frame: CGRect(x: 20, y: 100, width: 100, height: 60))
        dimmed.layer.backgroundColor = green.cgColor
        let filter = CALayer()
        filter.frame = dimmed.bounds
        filter.compositingFilter = "multiplyBlendMode"
        filter.backgroundColor = UIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1).cgColor
        filter.zPosition = .greatestFiniteMagnitude
        dimmed.layer.addSublayer(filter)
        show(dimmed)
        let s = try screen()
        let node = try XCTUnwrap(allNodes(s).first { styleMap($0)["mix-blend-mode"] == "multiply" })
        XCTAssertEqual(styleMap(node)["background-color"], "#808080")
        assertPlaced(node, in: s, like: dimmed)
    }

    func testABoxShadowLayerIsAShadowWithItsOffsetAndSpread() throws {
        let card = FabricView(frame: CGRect(x: 40, y: 100, width: 100, height: 60))
        card.layer.backgroundColor = green.cgColor
        let shadow = CALayer()
        shadow.frame = card.bounds
        shadow.shadowColor = UIColor.black.cgColor
        shadow.shadowOffset = .zero
        shadow.shadowOpacity = 1
        shadow.shadowRadius = 5
        // Spread by 2 and moved down by 4.
        shadow.shadowPath = CGPath(rect: card.bounds.insetBy(dx: -2, dy: -2).offsetBy(dx: 0, dy: 4), transform: nil)
        let mask = CAShapeLayer()
        mask.fillRule = .evenOdd
        let outside = CGMutablePath()
        outside.addRect(card.bounds)
        outside.addRect(card.bounds.insetBy(dx: -30, dy: -30))
        mask.path = outside
        shadow.mask = mask
        card.layer.addSublayer(shadow)
        show(card)
        let s = try screen()
        let node = try XCTUnwrap(allNodes(s).first { styleMap($0)["box-shadow"]?.hasPrefix("0px 4px") == true })
        XCTAssertEqual(styleMap(node)["box-shadow"], "0px 4px 10px 2px #000000")
        assertPlaced(node, in: s, like: card)
    }

    // MARK: - Inputs

    func testTheMultilinePlaceholderIsShownWhileItsLabelIs() throws {
        let input = FabricTextView(frame: CGRect(x: 20, y: 100, width: 240, height: 80))
        XCTAssertEqual(ClassInfo.of(input).react, .textView)
        input.setPlaceholder("Write a note")
        show(input)
        let s = try screen()
        let placeholder = try node("Write a note", in: s)
        XCTAssertEqual(styleMap(placeholder)["color"], "#0000ff")
        assertPlaced(placeholder, in: s, like: input.placeholderView)

        input.text = "typed"
        input.placeholderView.isHidden = true
        let typed = try screen()
        XCTAssertEqual(allTexts(typed), ["*****"], "what is typed is masked, the placeholder is gone")
    }
}
#endif
