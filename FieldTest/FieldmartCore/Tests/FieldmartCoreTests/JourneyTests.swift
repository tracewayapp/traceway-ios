import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import XCTest
@testable import FieldmartCore

final class JourneyTests: XCTestCase {
    /// The example of `02-APP-SPEC.md` §5.1, plus one step of every other kind.
    static let sample = """
    {
      "version": 1,
      "viewport": { "width": 412, "height": 892 },
      "scenarios": {
        "S5-checkout": {
          "launch": "cold",
          "start": "home",
          "durationMs": 90000,
          "steps": [
            { "t": 0,     "do": "waitFor",    "id": "fm-home-grid", "timeoutMs": 15000 },
            { "t": 2000,  "do": "tap",        "id": "fm-nav-checkout" },
            { "t": 3500,  "do": "checkpoint", "name": "s5-form-empty", "shows": ["Contact", "Full name"], "hides": [] },
            { "t": 4000,  "do": "tap",        "id": "fm-checkout-name" },
            { "t": 4500,  "do": "type",       "text": "Ada Fieldtest", "perCharMs": 120 },
            { "t": 7000,  "do": "checkpoint", "name": "s5-name-typed", "shows": ["Contact"], "hides": ["Ada Fieldtest"],
              "masked": ["fm-checkout-name"] },
            { "t": 8000,  "do": "fling", "id": "fm-checkout-form", "dir": "up", "distance": 0.6, "durationMs": 250 },
            { "t": 9000,  "do": "drag", "id": "fm-checkout-tip", "from": [0.1, 0.5], "to": {"x": 0.5, "y": 0.5},
              "durationMs": 800 },
            { "t": 10000, "do": "pick", "id": "fm-checkout-country", "value": "Norway" },
            { "t": 11000, "do": "pick", "id": "fm-checkout-date", "value": 14 },
            { "t": 12000, "do": "paste", "text": "xyz" },
            { "t": 13000, "do": "key", "name": "back" },
            { "t": 14000, "do": "fault", "mode": "refuse", "seconds": 45 },
            { "t": 15000, "do": "wiggle", "id": "fm-nav-home" },
            { "t": 16000, "do": "idle", "ms": 2000, "extra": true }
          ]
        },
        "S6": { "durationMs": 300000, "steps": [ { "t": 0, "do": "waitFor", "id": "fm-home-grid" } ] }
      }
    }
    """

    func testSampleParses() throws {
        let journey = try Journey.load(Data(JourneyTests.sample.utf8))
        XCTAssertEqual(journey.version, 1)
        XCTAssertEqual(journey.viewport, Journey.Viewport(width: 412, height: 892))
        let (key, scenario) = try XCTUnwrap(journey.scenario(named: "S5"))
        XCTAssertEqual(key, "S5-checkout")
        XCTAssertEqual(scenario.durationMs, 90_000)
        XCTAssertEqual(scenario.steps.count, 15)
        XCTAssertEqual(scenario.steps[0].action, .waitFor)
        XCTAssertEqual(scenario.steps[0].timeoutMs, 15_000)
        XCTAssertEqual(scenario.checkpoints.map { $0.name }, ["s5-form-empty", "s5-name-typed"])
        XCTAssertEqual(scenario.steps[5].masked, ["fm-checkout-name"])
        XCTAssertEqual(scenario.steps[4].nominalDurationMs, 13 * 120)
        XCTAssertEqual(scenario.steps[6].dir, "up")
        XCTAssertEqual(scenario.steps[6].distance, 0.6)
        XCTAssertEqual(scenario.steps[7].from, FractionPoint(x: 0.1, y: 0.5))
        XCTAssertEqual(scenario.steps[7].to, FractionPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(scenario.steps[8].value, "Norway")
        XCTAssertEqual(scenario.steps[9].value, "14")
        XCTAssertEqual(scenario.steps[11].name, "back")
        XCTAssertEqual(scenario.steps[12].seconds, 45)
        XCTAssertEqual(scenario.steps[13].action, .other("wiggle"))
        XCTAssertEqual(scenario.steps[14].ms, 2000)
        XCTAssertEqual(journey.scenario(named: "S6")?.key, "S6")
        XCTAssertNil(journey.scenario(named: "S9"))
        XCTAssertTrue(journey.ids.contains("fm-checkout-name"))
    }

    func testExpiryFieldUnderTheTabBarNeedsAnotherScroll() {
        let screen = CGRect(x: 0, y: 0, width: 440, height: 956)
        let form = CGRect(x: 0, y: 100, width: 440, height: 773)
        // S8 step 112. After the keyboard closed, the old tap at (122, 915.7)
        // selected Markets. Only the field's location after scrolling is safe.
        let expiry = CGRect(x: 32, y: 895.7, width: 180, height: 40)
        XCTAssertNil(Step.tapPoint(in: expiry, on: screen, visibleArea: form))
        let moved = expiry.offsetBy(dx: 0, dy: -449)
        let point = Step.tapPoint(in: moved, on: screen, visibleArea: form)
        XCTAssertEqual(point, CGPoint(x: moved.midX, y: moved.midY))
    }

    func testTapRejectsCoveredAndOffscreenFields() {
        let screen = CGRect(x: 0, y: 0, width: 440, height: 956)
        let aboveKeyboard = CGRect(x: 0, y: 100, width: 440, height: 520)
        let field = CGRect(x: 32, y: 600, width: 180, height: 40)
        XCTAssertNil(Step.tapPoint(in: field, on: screen, visibleArea: aboveKeyboard))
        XCTAssertNil(Step.tapPoint(in: field.offsetBy(dx: 0, dy: -540), on: screen, visibleArea: aboveKeyboard))
        XCTAssertNil(Step.tapPoint(in: field.offsetBy(dx: 0, dy: 400), on: screen))
        XCTAssertNil(Step.tapPoint(in: .zero, on: screen))
    }

    func testTapCanStillSelectATabAndUsesTheOnscreenPartOfAControl() {
        let screen = CGRect(x: 0, y: 0, width: 440, height: 956)
        let tab = CGRect(x: 101, y: 877, width: 84, height: 54)
        XCTAssertEqual(Step.tapPoint(in: tab, on: screen), CGPoint(x: 143, y: 904))
        let clipped = CGRect(x: -60, y: 300, width: 100, height: 40)
        XCTAssertEqual(Step.tapPoint(in: clipped, on: screen), CGPoint(x: 20, y: 320))
    }

    func testTypingKeepsTheFocusedEditorWhenIdentifiersRepeat() {
        // S5 and S6 expose an Other before the TextField with the same ID.
        // Sending text to the first match causes XCTest to abort the journey.
        let id = "fm-checkout-name"
        let elements = [(id: id, kind: "Other", focused: false), (id: id, kind: "TextField", focused: true)]
        let editor = Step.prepareForTyping(in: id, focusedField: {
            elements.first(where: { $0.focused }).map { ($0.id, $0.kind) }
        }) { _ in XCTFail("Already focused") }
        XCTAssertEqual(editor, "TextField")
    }

    func testCheckoutRetryMovesALowControlBeforeTappingAgain() throws {
        let area = CGRect(x: 0, y: 104, width: 440, height: 765)
        // The date, gift and promo controls each missed twice at these
        // positions in S5 and S8. Move once without overshooting the middle.
        for y: CGFloat in [612.2, 763.3, 623.3] {
            let frame = CGRect(x: 20, y: y - 18, width: 400, height: 36)
            let dy = try XCTUnwrap(Step.checkoutRetryDrag(in: area, target: frame))
            XCTAssertLessThan(dy, 0)
            XCTAssertGreaterThanOrEqual(dy, -area.height / 4)
            XCTAssertGreaterThanOrEqual(frame.midY + dy, area.midY)
            XCTAssertTrue(area.contains(frame.offsetBy(dx: 0, dy: dy)))
        }
    }

    func testCheckoutRetryLeavesUpperAndCoveredControlsToNormalReveal() {
        let area = CGRect(x: 0, y: 104, width: 440, height: 765)
        let field = CGRect(x: 20, y: 240, width: 400, height: 36)
        XCTAssertNil(Step.checkoutRetryDrag(in: area, target: field))
        XCTAssertNil(Step.checkoutRetryDrag(in: area, target: field.offsetBy(dx: 0, dy: 610)))
        XCTAssertNil(Step.checkoutRetryDrag(in: area, target: .zero))
        XCTAssertNil(Step.checkoutRetryDrag(in: .zero, target: field))
    }

    func testFeedFieldWithFocusButNoKeyboardGetsOneMoreTap() {
        // S4 step 31. The feed field already had focus when the first
        // keyboard query timed out. The second tap brings up the number pad.
        let id = "fm-feed-goto-field"
        var taps = [String]()
        let editor = Step.prepareForTyping(in: id, keyboardReady: { !taps.isEmpty }, focusedField: {
            (id, "Feed")
        }) { taps.append($0) }
        XCTAssertEqual(taps, [id])
        XCTAssertEqual(editor, "Feed")
    }

    func testKeyboardRetryStillRequiresTheKeyboardAndTheIntendedField() {
        let id = "fm-feed-goto-field"
        for keyboardReturns in [false, true] {
            var taps = 0
            let editor = Step.prepareForTyping(in: id, keyboardReady: {
                taps > 0 && keyboardReturns
            }, focusedField: {
                (keyboardReturns && taps > 0 ? "other" : id, "Editor")
            }) { _ in taps += 1 }
            XCTAssertEqual(taps, 1)
            XCTAssertNil(editor)
        }
    }

    func testPromoEntryRefocusesAfterThePreviousTapMissed() {
        // S8 step 271. A visible keyboard still belonged to the cardholder
        // field when the driver was about to send the promo code.
        var focused = "fm-checkout-cardname"
        var fields = [focused: "Cardholder"]
        let editor = Step.prepareForTyping(in: "fm-checkout-promo", focusedField: {
            (focused, focused)
        }) { focused = $0 }
        if let editor { fields[editor, default: ""] += "FIELD1" }
        XCTAssertEqual(fields["fm-checkout-cardname"], "Cardholder")
        XCTAssertEqual(fields["fm-checkout-promo"], "FIELD1")
    }

    func testTypingStopsIfTheRequestedFieldNeverGetsFocus() {
        var taps = [String]()
        let editor = Step.prepareForTyping(in: "fm-checkout-cvv", focusedField: {
            ("fm-checkout-expiry", "Expiry")
        }) { taps.append($0) }
        XCTAssertNil(editor)
        XCTAssertEqual(taps, ["fm-checkout-cvv"])
    }

    func testTypingOnlyTapsWhenFocusIsMissing() {
        var focused: String?
        var taps = 0
        for _ in 0..<2 {
            let editor = Step.prepareForTyping(in: "fm-search-field", focusedField: {
                focused.map { ($0, "Search") }
            }) {
                taps += 1
                focused = $0
            }
            XCTAssertEqual(editor, "Search")
        }
        XCTAssertEqual(taps, 1)
    }

    func testDateWheelsCrossTheYearWithinTheCheckoutRange() throws {
        // S5 logged January 5 but left the picker at its March 22 maximum.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22)))
        let end = try XCTUnwrap(calendar.date(byAdding: .day, value: 90, to: start))
        let pick = try XCTUnwrap(Step.dateSelection("+14d", from: start, timeZone: calendar.timeZone))
        XCTAssertEqual(pick.text, "2027-01-05")

        var selected = start
        for wheel in pick.wheels {
            var date = calendar.dateComponents([.year, .month, .day], from: selected)
            switch wheel.index {
            case 0:
                XCTAssertEqual(wheel.value, "January")
                date.month = 1
            case 1: date.day = Int(wheel.value)
            case 2: date.year = Int(wheel.value)
            default: XCTFail("Unexpected date wheel")
            }
            let adjusted = try XCTUnwrap(calendar.date(from: date))
            selected = min(end, max(start, adjusted))
        }
        XCTAssertEqual(FMFormat.checkoutDate(selected, timeZone: calendar.timeZone), pick.text)
    }

    func testCheckoutDateKeepsTheDeviceDayInTheOrder() throws {
        for name in ["Asia/Tokyo", "Europe/Oslo", "America/Toronto"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: name))
            let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 5)))
            XCTAssertEqual(FMFormat.checkoutDate(midnight, timeZone: calendar.timeZone), "2027-01-05", name)
        }
    }

    func testRelativeDateUsesTheRunStartInTheDeviceTimeZone() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T16:30:00Z"))
        XCTAssertEqual(Step.dateSelection("+14d", from: start, timeZone: utc)?.text, "2027-01-04")
        XCTAssertEqual(Step.dateSelection("+14d", from: start, timeZone: tokyo)?.text, "2027-01-05")
    }

    func testExplicitDateMustBeARealCalendarDay() throws {
        let start = Date(timeIntervalSince1970: 0)
        let date = try XCTUnwrap(Step.dateSelection("2028-02-29", from: start))
        XCTAssertEqual(date.text, "2028-02-29")
        XCTAssertEqual(date.wheels.map { $0.value }, ["2028", "February", "29"])
        XCTAssertNil(Step.dateSelection("2027-02-29", from: start))
        XCTAssertNil(Step.dateSelection("unknown", from: start))
    }

    func testTiming() {
        let timing = StepTiming(index: 3, action: "tap", dueEpochMs: 1000, startEpochMs: 2600, endEpochMs: 2700)
        XCTAssertEqual(timing.lateMs, 1600)
        XCTAssertTrue(timing.isLate)
        XCTAssertFalse(StepTiming(index: 0, action: "tap", dueEpochMs: 1000, startEpochMs: 900, endEpochMs: 950).isLate)
    }

    /// The shared journey (vendored into `FieldTest/shared/` by
    /// `tools/bin/sync-shared`): every scenario parses, steps are in time
    /// order, every checkpoint is named, and every id has the spec's form.
    func testSharedJourney() throws {
        let url = JourneyTests.sharedDirectory.appendingPathComponent("journey.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("no shared/journey.json yet (run tools/bin/sync-shared)")
        }
        let journey = try Journey.load(Data(contentsOf: url))
        XCTAssertFalse(journey.scenarios.isEmpty)
        for name in ["S0", "S1", "S2", "S3", "S4", "S5", "S6", "S8"] {
            XCTAssertNotNil(journey.scenario(named: name), "scenario \(name)")
        }
        let idPattern = try NSRegularExpression(pattern: "^fm-[a-z0-9]+(-[A-Za-z0-9]+)*$")
        XCTAssertEqual(journey.lateMs, 1500)
        XCTAssertEqual(journey.rules?.revealMs, 900)
        // The S3 crosshair: a held drag, a checkpoint during it, then the release.
        let s3 = try XCTUnwrap(journey.scenario(named: "S3")?.scenario)
        let hold = try XCTUnwrap(s3.steps.firstIndex { $0.action == .drag && $0.hold == true })
        XCTAssertEqual(s3.steps[hold + 1].during, "drag")
        XCTAssertEqual(s3.steps[hold + 2].action, .release)
        XCTAssertEqual(s3.steps[hold].from, FractionPoint(x: 0.1, y: 0.5))
        let s5 = try XCTUnwrap(journey.scenario(named: "S5")?.scenario)
        XCTAssertEqual(s5.steps.first { $0.action == .type }?.into, "fm-checkout-name")
        XCTAssertEqual(s5.steps.first { $0.action == .pick && $0.id == "fm-checkout-date" }.flatMap { $0.value }
            .flatMap(Step.dayOffset), 14)
        XCTAssertTrue(s5.steps.contains { $0.reveal == true })
        XCTAssertFalse(try XCTUnwrap(journey.scenario(named: "S3-svg")?.scenario).exists(on: "ios"))
        XCTAssertEqual(try XCTUnwrap(journey.scenario(named: "S7a")?.scenario).variant, "buffer")
        let s7b = try XCTUnwrap(journey.scenario(named: "S7b")?.scenario)
        XCTAssertTrue(s7b.steps(on: "ios").contains { $0.action == .relaunch })
        XCTAssertFalse(s7b.steps(on: "web").contains { $0.action == .relaunch })
        XCTAssertEqual(try XCTUnwrap(journey.scenario(named: "S7i")?.scenario).settings?["fmRemote"], "1")
        for (key, scenario) in journey.scenarios {
            var last = -1
            for (index, step) in scenario.steps.enumerated() {
                XCTAssertGreaterThanOrEqual(step.t, last, "\(key) step \(index) out of order")
                last = step.t
                if step.action == .checkpoint { XCTAssertNotNil(step.name, "\(key) step \(index) has no name") }
                if case .other(let raw) = step.action { XCTFail("\(key) step \(index): unknown step kind \(raw)") }
                if let id = step.id {
                    let range = NSRange(id.startIndex..., in: id)
                    XCTAssertNotNil(idPattern.firstMatch(in: id, range: range), "\(key) step \(index): id \(id)")
                }
            }
            XCTAssertLessThanOrEqual(scenario.lastStepEndMs, scenario.durationMs, "\(key) ends after durationMs")
        }
        // ids.json lists every id the journey uses.
        let idsURL = JourneyTests.sharedDirectory.appendingPathComponent("ids.json")
        let ids = try JSONValue.parse(Data(contentsOf: idsURL))
        let listed = Set(ids.items("ids").compactMap { $0.string })
        XCTAssertEqual(listed.count, 157)
        XCTAssertTrue(Set(journey.ids).isSubset(of: listed), "\(Set(journey.ids).subtracting(listed))")
    }

    /// `FieldTest/shared/`, found from this file's path.
    static var sharedDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // FieldmartCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // FieldmartCore
            .deletingLastPathComponent()  // FieldTest
            .appendingPathComponent("shared")
    }
}
