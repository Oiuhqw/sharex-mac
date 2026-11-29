import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Rect math shared by the overlay and the capture engine.
///
/// Coordinate spaces:
/// - Cocoa global: points, origin bottom-left of the primary screen, y up (NSScreen.frame).
/// - Display top-left: points, origin top-left of one display, y down (ScreenCaptureKit sourceRect).
/// - Image pixels: display top-left scaled by the display's backing scale.
///
/// Point rects are `CGRect` (always display top-left unless a name says Cocoa). Pixel rects are
/// `PixelRect`, a separate integer type, so passing points where pixels are expected does not compile.
public enum Geometry {
    private static let pixelRoundingTolerance: CGFloat = 1e-6
    private static let maxSafeCoordinate = CGFloat(Int.max / 4)

    private static func clampedInt(_ value: CGFloat) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(max(-maxSafeCoordinate, value), maxSafeCoordinate))
    }

    /// The normalized rect spanned by two drag points.
    public static func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// Converts a rect in Cocoa global space to top-left points local to `screenFrame`.
    public static func cocoaToDisplayTopLeft(_ r: CGRect, screenFrame s: CGRect) -> CGRect {
        CGRect(x: r.minX - s.minX, y: s.maxY - r.maxY, width: r.width, height: r.height)
    }

    /// Scales a point rect to pixels and snaps outward to whole pixels so a selection never loses an edge.
    public static func pixelRect(_ r: CGRect, scale: CGFloat) -> PixelRect {
        guard scale.isFinite, scale > 0, !r.isNull,
              r.minX.isFinite, r.minY.isFinite, r.maxX.isFinite, r.maxY.isFinite else {
            return PixelRect(x: 0, y: 0, w: 0, h: 0)
        }
        // A tiny epsilon keeps rects that came from whole pixels (p / scale * scale) from growing by one.
        let e = pixelRoundingTolerance
        let x0 = clampedInt((r.minX * scale + e).rounded(.down)), y0 = clampedInt((r.minY * scale + e).rounded(.down))
        let x1 = clampedInt((r.maxX * scale - e).rounded(.up)), y1 = clampedInt((r.maxY * scale - e).rounded(.up))
        return PixelRect(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
    }

    public static func capturePixels(_ r: CGRect, scale: CGFloat, width: Int, height: Int) -> PixelRect? {
        guard scale.isFinite, scale > 0, width > 0, height > 0, width < Int.max / 4, height < Int.max / 4,
              r.origin.x.isFinite, r.origin.y.isFinite, r.width.isFinite, r.height.isFinite,
              r.maxX.isFinite, r.maxY.isFinite else { return nil }
        let boundW = CGFloat(width) / scale, boundH = CGFloat(height) / scale
        guard boundW.isFinite, boundH.isFinite, boundW > 0, boundH > 0 else { return nil }
        let clipped = r.intersection(CGRect(x: 0, y: 0, width: boundW, height: boundH))
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        return pixelRect(clipped, scale: scale).clamped(width: width, height: height)
    }

    public static func fullyCoveredPixels(_ r: CGRect, scale: CGFloat, width: Int, height: Int) -> PixelRect? {
        guard let outer = capturePixels(r, scale: scale, width: width, height: height) else { return nil }
        let clipped = r.intersection(CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: CGFloat(height) / scale))
        let e = pixelRoundingTolerance
        let x = max(outer.x, clampedInt(ceil(clipped.minX * scale - e)))
        let y = max(outer.y, clampedInt(ceil(clipped.minY * scale - e)))
        let right = min(outer.maxX, clampedInt(floor(clipped.maxX * scale + e)))
        let bottom = min(outer.maxY, clampedInt(floor(clipped.maxY * scale + e)))
        return right > x && bottom > y ? PixelRect(x: x, y: y, w: right - x, h: bottom - y) : nil
    }

    /// Clamps `r` inside `bounds`. Returns nil when nothing remains.
    public static func clamp(_ r: CGRect, to bounds: CGRect) -> CGRect? {
        let i = r.intersection(bounds)
        return (i.isNull || i.width < 1 || i.height < 1) ? nil : i
    }

    /// The selection a crop-tool drag from `a` to `b` produces inside `bounds`, or nil when the drag is
    /// smaller than one image pixel. Callers keep the previous crop on nil instead of clearing it.
    public static func cropDrag(from a: CGPoint, to b: CGPoint, in bounds: CGRect, scale: CGFloat = 1) -> CGRect? {
        let r = rect(from: a, to: b).intersection(bounds)
        guard scale.isFinite, scale > 0, !r.isNull,
              r.width * scale >= 1 - pixelRoundingTolerance,
              r.height * scale >= 1 - pixelRoundingTolerance else { return nil }
        return r
    }

    /// The rect covers an area. The intersection of two rects that only touch at an edge or a corner does not.
    public static func hasArea(_ r: CGRect) -> Bool { !r.isNull && r.width > 0 && r.height > 0 }

    /// Bounding box of all frames (the virtual desktop).
    public static func union(_ frames: [CGRect]) -> CGRect {
        frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
    }

    /// Bounding box of a point list.
    public static func bounds(of pts: [CGPoint]) -> CGRect {
        guard let first = pts.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts.dropFirst() {
            if p.x < minX { minX = p.x } else if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y } else if p.y > maxY { maxY = p.y }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Distance from `p` to segment `a`-`b`.
    public static func distance(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        distanceSquared(p, toSegment: a, b).squareRoot()
    }

    static func distanceSquared(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        let t = len2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        let cx = a.x + t * dx - p.x, cy = a.y + t * dy - p.y
        return cx * cx + cy * cy
    }

    static func signedDistance(_ p: CGPoint, toEllipse r: CGRect) -> CGFloat {
        var a = r.width / 2, b = r.height / 2
        var x = abs(p.x - r.midX), y = abs(p.y - r.midY)
        guard a > 0, b > 0, a.isFinite, b.isFinite, x.isFinite, y.isFinite else { return .infinity }
        if a < b { swap(&a, &b); swap(&x, &y) }
        let scale = max(a, max(x, y))
        a /= scale; b /= scale; x /= scale; y /= scale
        if a == b { return (hypot(x, y) - a) * scale }
        if x == 0 { return (y - b) * scale }

        let difference = (a - b) * (a + b)
        let nearest: CGPoint
        if y == 0 {
            let c = min(1, a * x / difference)
            nearest = CGPoint(x: a * c, y: b * sqrt(max(0, 1 - c * c)))
        } else {
            var lower: CGFloat = 0, upper: CGFloat = .pi / 2
            for _ in 0..<64 {
                let angle = (lower + upper) / 2
                let s = sin(angle), c = cos(angle)
                let distanceDerivative = a * x * s - b * y * c - difference * s * c
                if distanceDerivative > 0 { upper = angle }
                else { lower = angle }
            }
            let angle = (lower + upper) / 2
            nearest = CGPoint(x: a * cos(angle), y: b * sin(angle))
        }
        let distance = hypot(x - nearest.x, y - nearest.y) * scale
        return hypot(x / a, y / b) <= 1 ? -distance : distance
    }

    /// The two barb end points of an arrow head at `tip`, pointing away from `tail`.
    public static func arrowHead(tail: CGPoint, tip: CGPoint, length: CGFloat, spread: CGFloat = .pi / 7) -> (CGPoint, CGPoint) {
        let angle = atan2(tip.y - tail.y, tip.x - tail.x)
        func barb(_ d: CGFloat) -> CGPoint {
            CGPoint(x: tip.x - length * cos(angle + d), y: tip.y - length * sin(angle + d))
        }
        return (barb(spread), barb(-spread))
    }
}

/// The eight resize handles of a rect, plus the move body.
public enum Handle: CaseIterable, Sendable, Equatable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    /// Handle centre on `r` (y-down: "top" is minY).
    public func point(on r: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: r.minX, y: r.minY)
        case .top: CGPoint(x: r.midX, y: r.minY)
        case .topRight: CGPoint(x: r.maxX, y: r.minY)
        case .right: CGPoint(x: r.maxX, y: r.midY)
        case .bottomRight: CGPoint(x: r.maxX, y: r.maxY)
        case .bottom: CGPoint(x: r.midX, y: r.maxY)
        case .bottomLeft: CGPoint(x: r.minX, y: r.maxY)
        case .left: CGPoint(x: r.minX, y: r.midY)
        }
    }

    /// Returns `r` with this handle dragged by `d`, normalized so dragging past the opposite edge flips.
    public func resize(_ r: CGRect, by d: Offset) -> CGRect {
        var x0 = r.minX, y0 = r.minY, x1 = r.maxX, y1 = r.maxY
        switch self {
        case .topLeft: x0 += d.dx; y0 += d.dy
        case .top: y0 += d.dy
        case .topRight: x1 += d.dx; y0 += d.dy
        case .right: x1 += d.dx
        case .bottomRight: x1 += d.dx; y1 += d.dy
        case .bottom: y1 += d.dy
        case .bottomLeft: x0 += d.dx; y1 += d.dy
        case .left: x0 += d.dx
        }
        return Geometry.rect(from: CGPoint(x: x0, y: y0), to: CGPoint(x: x1, y: y1))
    }

    /// The handle within `tolerance` of `p`, if any.
    public static func hit(_ p: CGPoint, on r: CGRect, tolerance: CGFloat) -> Handle? {
        allCases.first { h in
            let c = h.point(on: r)
            return abs(c.x - p.x) <= tolerance && abs(c.y - p.y) <= tolerance
        }
    }
}

/// A drag delta. Own type because CGVector is not in swift-corelibs-foundation.
public struct Offset: Equatable, Sendable {
    public var dx, dy: CGFloat
    public init(dx: CGFloat, dy: CGFloat) { (self.dx, self.dy) = (dx, dy) }
    public init(from a: CGPoint, to b: CGPoint) { (dx, dy) = (b.x - a.x, b.y - a.y) }
}

/// An integer rect in image pixels, y-down. Distinct from point `CGRect`s on purpose.
public struct PixelRect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x, y, w, h: Int
    public init(x: Int, y: Int, w: Int, h: Int) { (self.x, self.y, self.w, self.h) = (x, y, w, h) }

    private static func satAdd(_ a: Int, _ b: Int) -> Int {
        let (v, o) = a.addingReportingOverflow(b)
        return o ? (b >= 0 ? Int.max : Int.min) : v
    }

    private static func satSub(_ a: Int, _ b: Int) -> Int {
        let (v, o) = a.subtractingReportingOverflow(b)
        return o ? (b <= 0 ? Int.max : Int.min) : v
    }

    public var maxX: Int { Self.satAdd(x, w) }
    public var maxY: Int { Self.satAdd(y, h) }
    public var isEmpty: Bool { w <= 0 || h <= 0 }
    public var description: String { "\(x),\(y) \(w)x\(h)" }

    public func intersection(_ other: PixelRect) -> PixelRect? {
        let left = max(x, other.x), top = max(y, other.y), right = min(maxX, other.maxX), bottom = min(maxY, other.maxY)
        guard right > left, bottom > top else { return nil }
        return PixelRect(x: left, y: top, w: Self.satSub(right, left), h: Self.satSub(bottom, top))
    }

    public func adjusted(dx: Int, dy: Int, resizing: Bool, width: Int, height: Int) -> PixelRect {
        if resizing {
            let maxW = max(1, Self.satSub(width, x)), maxH = max(1, Self.satSub(height, y))
            return PixelRect(x: x, y: y, w: min(max(1, Self.satAdd(w, dx)), maxW), h: min(max(1, Self.satAdd(h, dy)), maxH))
        }
        let maxXPos = max(0, Self.satSub(width, w)), maxYPos = max(0, Self.satSub(height, h))
        return PixelRect(x: min(max(0, Self.satAdd(x, dx)), maxXPos), y: min(max(0, Self.satAdd(y, dy)), maxYPos), w: w, h: h)
    }

    /// Intersection with an image of `width`×`height`. Nil when nothing remains.
    public func clamped(width: Int, height: Int) -> PixelRect? {
        let x0 = max(0, x), y0 = max(0, y), x1 = min(width, maxX), y1 = min(height, maxY)
        guard x1 > x0, y1 > y0 else { return nil }
        return PixelRect(x: x0, y: y0, w: Self.satSub(x1, x0), h: Self.satSub(y1, y0))
    }

    /// Back to display top-left points.
    public func points(scale: CGFloat) -> CGRect {
        CGRect(x: CGFloat(x) / scale, y: CGFloat(y) / scale, width: CGFloat(w) / scale, height: CGFloat(h) / scale)
    }

    /// For CoreGraphics calls (`CGImage.cropping`, contexts). Pixel space, not points.
    public var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }

    /// The same rect in a y-up image of `height` pixels (CoreImage).
    public func flippedY(height: Int) -> PixelRect { PixelRect(x: x, y: Self.satSub(height, maxY), w: w, h: h) }
}

/// The numbers behind blur and pixelate. The pixels themselves are made by CoreImage in the app;
/// these are the parts that decide how strong the redaction is and where the grid sits.
public enum EffectMath {
    /// Weakest redaction strength in points (security review N1: 2 px left small text readable).
    public static let minStrength: Double = 8

    /// Gaussian sigma in pixels. Three box passes of radius r approximate σ = r; strength is floored at
    /// `minStrength` points so even the weakest setting does not leave small text readable.
    public static func blurSigma(strength: Double, scale: CGFloat) -> Double { flooredPixels(strength: strength, scale: scale) }

    /// Pixelate block size in pixels; floored at `minStrength` points like blur.
    public static func pixelateBlock(strength: Double, scale: CGFloat) -> Double { flooredPixels(strength: strength, scale: scale) }

    private static func flooredPixels(strength: Double, scale: CGFloat) -> Double {
        let sc = Double(scale).isFinite && scale > 0 ? Double(scale) : 1
        let v = max(minStrength, strength) * sc
        return v.isFinite ? max(minStrength, v) : minStrength
    }

    /// CIPixellate centre for a region given in y-up pixels. Blocks are laid out from this point, so using
    /// the region's top-left corner makes the first block start exactly at the region's top-left, as in ShareX.
    public static func pixelateCenter(yUp r: PixelRect) -> CGPoint { CGPoint(x: r.x, y: r.maxY) }
}
