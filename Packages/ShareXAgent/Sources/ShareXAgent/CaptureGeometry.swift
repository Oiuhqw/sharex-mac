import Foundation

public struct CapturePixelSize: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
}

public enum CaptureGeometry {
    public static func validate(region: CaptureRegion, target: CaptureTarget) throws {
        guard target.kind == .display else { throw AgentFailure(.invalidRequest, "Regions require a display target.") }
        let components = [region.x, region.y, region.width, region.height, target.widthPoints, target.heightPoints]
        guard components.allSatisfy(\.isFinite), region.x >= 0, region.y >= 0, region.width > 0, region.height > 0,
              region.x + region.width <= target.widthPoints, region.y + region.height <= target.heightPoints else {
            throw AgentFailure(.invalidRequest, "The region must fit inside the selected display in logical points.")
        }
    }

    /// The display that holds the largest part of a window, and that part as a region of the display.
    /// The frames use global points with a top-left origin. The region uses whole points and stays inside the
    /// display, so `validate(region:target:)` accepts it.
    public static func placement(of window: CaptureRegion, on displays: [(token: String, frame: CaptureRegion)])
        -> (display: String, region: CaptureRegion)? {
        func finite(_ frame: CaptureRegion) -> Bool { [frame.x, frame.y, frame.width, frame.height].allSatisfy(\.isFinite) }
        guard finite(window) else { return nil }
        var best: (display: String, region: CaptureRegion)?
        for display in displays where finite(display.frame) {
            let left = max(0, (window.x - display.frame.x).rounded(.down))
            let top = max(0, (window.y - display.frame.y).rounded(.down))
            let right = min(display.frame.width.rounded(.down), (window.x + window.width - display.frame.x).rounded(.up))
            let bottom = min(display.frame.height.rounded(.down), (window.y + window.height - display.frame.y).rounded(.up))
            guard right > left, bottom > top else { continue }
            let region = CaptureRegion(x: left, y: top, width: right - left, height: bottom - top)
            if best.map({ $0.region.width * $0.region.height < region.width * region.height }) ?? true {
                best = (display.token, region)
            }
        }
        return best
    }

    public static func recordingSize(widthPixels: Int, heightPixels: Int) throws -> CapturePixelSize {
        guard widthPixels > 0, heightPixels > 0 else { throw AgentFailure(.invalidRequest, "The capture dimensions must be positive.") }
        let limits = CaptureLimits()
        let factor = min(1, min(Double(limits.maxWidthPixels) / Double(widthPixels), Double(limits.maxHeightPixels) / Double(heightPixels)))
        let width = Int(Double(widthPixels) * factor) / 2 * 2
        let height = Int(Double(heightPixels) * factor) / 2 * 2
        guard width >= 2, height >= 2 else { throw AgentFailure(.invalidRequest, "The selected region is too thin for H.264 video. Select a wider or taller region.") }
        return CapturePixelSize(width: width, height: height)
    }
}
