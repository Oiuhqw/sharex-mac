import XCTest
@testable import ShareXCore

/// Bugs found in the final validation pass (static review and fuzz round 2).
final class FinalReviewRegressionTests: XCTestCase {
    private func json(_ s: String) -> AppSettings { AppSettings.decode(Data(s.utf8)) }

    // toolStyles is a [ShapeKind: ShapeStyle], which JSONEncoder writes as a flat [key, value, …] array.
    // Settings written before borderColor existed: synthesized decoding threw on the missing key and
    // reset every capture option to its default.
    func testOldSettingsWithoutBorderColorKeepTheirOptions() {
        let s = json(#"{"options":{"delaySeconds":3,"showCursor":true,"showMagnifier":false,"borderWidth":5,"shadow":true,"openEditor":false}}"#)
        XCTAssertEqual(s.options.delaySeconds, 3)
        XCTAssertTrue(s.options.showCursor)
        XCTAssertFalse(s.options.showMagnifier)
        XCTAssertEqual(s.options.borderWidth, 5)
        XCTAssertTrue(s.options.shadow)
        XCTAssertFalse(s.options.openEditor)
        XCTAssertEqual(s.options.borderColor, CaptureOptions().borderColor)
    }

    func testToolStyleMissingAFieldKeepsTheRest() {
        let s = json(#"{"toolStyles":["arrow",{"color":{"r":0,"g":1,"b":0,"a":1},"width":7}]}"#)
        XCTAssertEqual(s.toolStyles[.arrow]?.width, 7)
        XCTAssertEqual(s.toolStyles[.arrow]?.color, .green.with(g: 1, r: 0, b: 0))
        XCTAssertEqual(s.toolStyles[.arrow]?.fontSize, ShapeStyle().fontSize)
    }

    // A hand-edited border width of Int.max made Export.decorate trap converting Double to Int.
    func testOutOfRangeValuesAreClampedOnLoad() {
        let s = json(#"{"options":{"delaySeconds":-5,"borderWidth":9223372036854775807,"borderColor":{"r":7,"g":-1,"b":0.5,"a":2}},"#
                     + #""toolStyles":["blur",{"color":{"r":0,"g":0,"b":0,"a":1},"width":-3,"opacity":0,"filled":false,"fontSize":1e300,"strength":1e9}]}"#)
        XCTAssertEqual(s.options.delaySeconds, 0)
        XCTAssertEqual(s.options.borderWidth, CaptureOptions.maxBorderWidth)
        XCTAssertEqual(s.options.borderColor, RGBA(1, 0, 0.5, 1))
        let b = s.toolStyles[.blur]
        XCTAssertEqual(b?.width, 0); XCTAssertEqual(b?.opacity, 0.1); XCTAssertEqual(b?.fontSize, 96); XCTAssertEqual(b?.strength, 90)
        XCTAssertEqual(AppSettings.decode(s.encoded()), s, "sanitized settings round-trip")
    }

    func testDelayAboveTheLimitIsClamped() {
        XCTAssertEqual(json(#"{"options":{"delaySeconds":100000}}"#).options.delaySeconds, CaptureOptions.maxDelaySeconds)
    }

    // Two captures in the same second overwrote each other's PNG.
    func testSaveNamesNeverCollide() {
        let d = Date(timeIntervalSince1970: 0), tz = TimeZone(identifier: "UTC")!
        var taken: Set<String> = []
        for _ in 0..<4 { taken.insert(AppSettings.uniqueFileName(for: d, timeZone: tz) { taken.contains($0) }) }
        XCTAssertEqual(taken, ["ShareX_1970-01-01_00-00-00.png", "ShareX_1970-01-01_00-00-00-2.png",
                               "ShareX_1970-01-01_00-00-00-3.png", "ShareX_1970-01-01_00-00-00-4.png"])
    }
}

private extension RGBA {
    func with(g: Double, r: Double, b: Double) -> RGBA { RGBA(r, g, b, a) }

}

final class RedactionStrengthFloorTests: XCTestCase {
    // Security N1: stored blur/pixelate strengths below 8 pt are raised; spotlight keeps its range.
    func testStoredWeakRedactionStrengthIsRaised() throws {
        let json = #"{"toolStyles":["blur",{"strength":2},"pixelate",{"strength":0},"spotlight",{"strength":2}]}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.toolStyles[.blur]?.strength, 8)
        XCTAssertEqual(s.toolStyles[.pixelate]?.strength, 8)
        XCTAssertEqual(s.toolStyles[.spotlight]?.strength, 2)
        XCTAssertEqual(ShapeStyle(strength: 3).sanitized(for: .blur).strength, 8)
    }

    // The toolbar offered width 1...40 and strength 2...90 while storage accepted 0...40 and 0...100.
    // A value at either end of a control must now be stored as the control gave it.
    func testEveryValueThatAControlOffersIsStoredUnchanged() {
        typealias Limits = ShapeStyle.Limits
        for kind in ShapeKind.allCases {
            for strength in [Limits.strength(for: kind).lowerBound, Limits.strength(for: kind).upperBound] {
                XCTAssertEqual(ShapeStyle(strength: strength).sanitized(for: kind).strength, strength, "\(kind) strength \(strength)")
            }
            for width in [Limits.width.lowerBound, Limits.width.upperBound] {
                XCTAssertEqual(ShapeStyle(width: width).sanitized(for: kind).width, width, "\(kind) width \(width)")
            }
            for size in [Limits.fontSize.lowerBound, Limits.fontSize.upperBound] {
                XCTAssertEqual(ShapeStyle(fontSize: size).sanitized(for: kind).fontSize, size, "\(kind) font size \(size)")
            }
            for opacity in [Limits.opacity.lowerBound, Limits.opacity.upperBound] {
                XCTAssertEqual(ShapeStyle(opacity: opacity).sanitized(for: kind).opacity, opacity, "\(kind) opacity \(opacity)")
            }
            // The defaults are values that the app itself produces, and width 0 is one of them.
            XCTAssertEqual(ShapeStyle.defaults(for: kind).sanitized(for: kind), ShapeStyle.defaults(for: kind), "\(kind) defaults")
        }
    }

    func testAValueOutsideAControlIsHeldToItsRange() {
        typealias Limits = ShapeStyle.Limits
        XCTAssertEqual(ShapeStyle(strength: 1e9).sanitized(for: .spotlight).strength, Limits.strength.upperBound)
        XCTAssertEqual(ShapeStyle(strength: -1).sanitized(for: .spotlight).strength, Limits.strength.lowerBound)
        XCTAssertEqual(ShapeStyle(strength: 0).sanitized(for: .pixelate).strength, EffectMath.minStrength)
        XCTAssertEqual(ShapeStyle(width: 1e9).sanitized().width, Limits.width.upperBound)
    }
}
