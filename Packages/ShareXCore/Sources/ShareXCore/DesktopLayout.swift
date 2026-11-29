import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Frozen display geometry. Raster allocation is a separate, crop-specific decision.
public struct DesktopLayout: Equatable, Sendable {
    public struct Display: Codable, Equatable, Sendable {
        public let id: UInt32
        public let frame: CGRect
        public let scale: CGFloat
        public init(id: UInt32, frame: CGRect, scale: CGFloat) {
            self.id = id; self.frame = frame; self.scale = scale
        }
    }
    public let displays: [Display]
    public let cocoaBounds: CGRect
    public var bounds: CGRect { CGRect(origin: .zero, size: cocoaBounds.size) }

    public init?(displays: [Display]) {
        guard !displays.isEmpty else { return nil }
        var seen = Set<UInt32>(minimumCapacity: displays.count)
        for d in displays {
            guard seen.insert(d.id).inserted else { return nil }
            let minX = d.frame.minX, minY = d.frame.minY, maxX = d.frame.maxX, maxY = d.frame.maxY, scale = d.scale
            guard minX.isFinite, abs(minX) < 1_000_000,
                  minY.isFinite, abs(minY) < 1_000_000,
                  maxX.isFinite, abs(maxX) < 1_000_000,
                  maxY.isFinite, abs(maxY) < 1_000_000,
                  scale.isFinite, scale > 0, scale <= 16,
                  d.frame.width > 0, d.frame.height > 0 else { return nil }
        }
        self.displays = displays
        cocoaBounds = Geometry.union(displays.map(\.frame))
    }

    public func point(cocoa p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - cocoaBounds.minX, y: cocoaBounds.maxY - p.y)
    }
    public func placement(_ display: Display) -> CGRect {
        Geometry.cocoaToDisplayTopLeft(display.frame, screenFrame: cocoaBounds)
    }
    public func participants(in crop: CGRect) -> [Display] {
        displays.filter { Geometry.hasArea(placement($0).intersection(crop)) }
    }
    public func scale(for crop: CGRect) -> CGFloat? { participants(in: crop).map(\.scale).max() }
    public func selection(_ rect: CGRect) -> CGRect? {
        guard !rect.isNull, rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
        let r = rect.intersection(bounds)
        // A rect that lies in a gap between displays has no scale.
        guard Geometry.hasArea(r), scale(for: r) != nil else { return nil }
        return r
    }
}
