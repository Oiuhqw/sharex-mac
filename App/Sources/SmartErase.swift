import AppKit
import ShareXCore

enum SmartErase {
    private static let patchSide = 32
    private typealias RGB = SIMD3<Double>
    private struct Sample {
        let x: Double, y: Double
        let color: RGB
    }
    private struct Plane {
        let origin: RGB, dx: RGB, dy: RGB
        func at(_ x: Double, _ y: Double) -> RGB { origin + dx * x + dy * y }
    }

    static func samplingArea(_ rect: PixelRect, scale: CGFloat, width: Int, height: Int) -> PixelRect {
        let halo = max(4, Int(min(32, ceil(12 * scale))))
        let x = max(0, rect.x - halo), y = max(0, rect.y - halo)
        return PixelRect(x: x, y: y, w: min(width, rect.maxX + halo) - x, h: min(height, rect.maxY + halo) - y)
    }

    /// The outer texel centers lie on the output corners.
    static func imageRect(for rect: CGRect) -> CGRect {
        let intervals = CGFloat(patchSide - 1)
        return rect.insetBy(dx: -rect.width / (2 * intervals), dy: -rect.height / (2 * intervals))
    }

    static func patch(source: DesktopImageSource, scale: CGFloat, output: PixelRect,
                      sample: PixelRect, exclusions: [PixelRect]) -> CGImage? {
        guard let reader = Imaging.context(width: 1, height: 1, flipped: false), let data = reader.data else { return nil }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let outputPoints = output.points(scale: scale), samplePoints = sample.points(scale: scale)
        let excludedPoints = exclusions.map { $0.points(scale: scale) }
        let bands = [
            PixelRect(x: sample.x, y: sample.y, w: sample.w, h: output.y - sample.y),
            PixelRect(x: sample.x, y: output.maxY, w: sample.w, h: sample.maxY - output.maxY),
            PixelRect(x: sample.x, y: output.y, w: output.x - sample.x, h: output.h),
            PixelRect(x: output.maxX, y: output.y, w: sample.maxX - output.maxX, h: output.h)
        ]
        var samples: [Sample] = []
        samples.reserveCapacity(512)
        reader.interpolationQuality = .none
        reader.setBlendMode(.copy)
        for band in bands where band.w > 0 && band.h > 0 {
            let columns = min(band.w, min(128, max(1, Int(sqrt(128 * Double(band.w) / Double(band.h))))))
            let rows = min(band.h, max(1, 128 / columns))
            for row in 0..<rows { for column in 0..<columns {
                let x = band.x + Int((Double(column) + 0.5) * Double(band.w) / Double(columns))
                let y = band.y + Int((Double(row) + 0.5) * Double(band.h) / Double(rows))
                let point = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                guard let tile = source.tiles.last(where: { $0.rect.contains(point) }) else { continue }
                let sx = floor((point.x - tile.rect.minX) * tile.scale), sy = floor((point.y - tile.rect.minY) * tile.scale)
                let footprint = CGRect(x: tile.rect.minX + sx / tile.scale, y: tile.rect.minY + sy / tile.scale,
                                       width: 1 / tile.scale, height: 1 / tile.scale)
                guard samplePoints.contains(footprint), !outputPoints.intersects(footprint),
                      !excludedPoints.contains(where: { $0.intersects(footprint) }),
                      let pixel = tile.image.cropping(to: CGRect(x: sx, y: sy, width: 1, height: 1)) else { continue }
                reader.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                guard bytes[3] == 255 else { continue }
                samples.append(Sample(x: Double((footprint.midX - outputPoints.midX) / outputPoints.width) * 2,
                                      y: Double((footprint.midY - outputPoints.midY) / outputPoints.height) * 2,
                                      color: RGB(Double(bytes[0]), Double(bytes[1]), Double(bytes[2])) / 255))
            } }
        }
        guard let plane = fit(samples) else { return nil }
        var pixels: [UInt8] = []
        pixels.reserveCapacity(patchSide * patchSide * 4)
        for row in 0..<patchSide { for column in 0..<patchSide {
            let x = 2 * Double(column) / Double(patchSide - 1) - 1
            let y = 2 * Double(row) / Double(patchSide - 1) - 1
            let color = plane.at(x, y)
            for channel in 0..<3 { pixels.append(UInt8((max(0, min(1, color[channel])) * 255).rounded())) }
            pixels.append(255)
        } }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: patchSide, height: patchSide, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: patchSide * 4,
                       space: Imaging.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func median(_ values: inout [Double]) -> Double {
        values.sort()
        return values[values.count / 2]
    }

    private static func residual(_ sample: Sample, _ plane: Plane) -> Double {
        let d = sample.color - plane.at(sample.x, sample.y)
        return max(abs(d.x), max(abs(d.y), abs(d.z)))
    }

    private static func fit(_ samples: [Sample]) -> Plane? {
        let count = samples.count
        guard count >= 12 else { return nil }
        var channel = [Double](repeating: 0, count: count)
        for i in 0..<count { channel[i] = samples[i].color.x }
        let mx = median(&channel)
        for i in 0..<count { channel[i] = samples[i].color.y }
        let my = median(&channel)
        for i in 0..<count { channel[i] = samples[i].color.z }
        let mz = median(&channel)
        let constant = Plane(origin: RGB(mx, my, mz), dx: .zero, dy: .zero)
        var weights = [Double](repeating: 1, count: count)
        var residuals = [Double](repeating: 0, count: count)
        var plane = solve(samples, weights: weights) ?? constant
        for _ in 0..<4 {
            for i in 0..<count {
                let r = residual(samples[i], plane)
                residuals[i] = r; channel[i] = r
            }
            let cutoff = max(3.0 / 255, median(&channel) * 4.685)
            for i in 0..<count {
                let ratio = residuals[i] / cutoff
                if ratio < 1 {
                    let t = 1 - ratio * ratio
                    weights[i] = t * t
                } else {
                    weights[i] = 0
                }
            }
            plane = solve(samples, weights: weights) ?? constant
        }
        var inliers = 0
        for i in 0..<count {
            let r = residual(samples[i], plane)
            channel[i] = r
            if r <= 12.0 / 255 { inliers += 1 }
        }
        guard median(&channel) <= 6.0 / 255, inliers * 5 >= count * 3 else { return nil }
        return plane
    }

    private static func solve(_ samples: [Sample], weights: [Double]) -> Plane? {
        var m00 = 0.0, m01 = 0.0, m02 = 0.0
        var m11 = 0.0, m12 = 0.0, m22 = 0.0
        var r0 = RGB.zero, r1 = RGB.zero, r2 = RGB.zero
        for i in 0..<samples.count {
            let w = weights[i]
            guard w > 0 else { continue }
            let s = samples[i]
            let wx = w * s.x, wy = w * s.y
            m00 += w; m01 += wx; m02 += wy
            m11 += wx * s.x; m12 += wx * s.y; m22 += wy * s.y
            r0 += s.color * w; r1 += s.color * wx; r2 += s.color * wy
        }
        var row0 = (m00, m01, m02, r0)
        var row1 = (m01, m11, m12, r1)
        var row2 = (m02, m12, m22, r2)
        // Column 0 pivot
        if abs(row1.0) > abs(row0.0) { swap(&row0, &row1) }
        if abs(row2.0) > abs(row0.0) { swap(&row0, &row2) }
        guard abs(row0.0) > 1e-8 else { return nil }
        let d0 = row0.0
        row0 = (1, row0.1 / d0, row0.2 / d0, row0.3 / d0)
        let f10 = row1.0
        row1 = (0, row1.1 - f10 * row0.1, row1.2 - f10 * row0.2, row1.3 - row0.3 * f10)
        let f20 = row2.0
        row2 = (0, row2.1 - f20 * row0.1, row2.2 - f20 * row0.2, row2.3 - row0.3 * f20)
        // Column 1 pivot
        if abs(row2.1) > abs(row1.1) { swap(&row1, &row2) }
        guard abs(row1.1) > 1e-8 else { return nil }
        let d1 = row1.1
        row1 = (0, 1, row1.2 / d1, row1.3 / d1)
        let f01 = row0.1
        row0 = (1, 0, row0.2 - f01 * row1.2, row0.3 - row1.3 * f01)
        let f21 = row2.1
        row2 = (0, 0, row2.2 - f21 * row1.2, row2.3 - row1.3 * f21)
        // Column 2 pivot
        guard abs(row2.2) > 1e-8 else { return nil }
        let d2 = row2.2
        let x2 = row2.3 / d2
        let x1 = row1.3 - x2 * row1.2
        let x0 = row0.3 - x2 * row0.2
        guard x0.x.isFinite && x0.y.isFinite && x0.z.isFinite
            && x1.x.isFinite && x1.y.isFinite && x1.z.isFinite
            && x2.x.isFinite && x2.y.isFinite && x2.z.isFinite else { return nil }
        return Plane(origin: x0, dx: x1, dy: x2)
    }
}
