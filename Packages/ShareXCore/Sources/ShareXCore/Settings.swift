import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A saved area relative to an anchor display, with optional participating display geometry.
public struct LastRegion: Codable, Equatable, Sendable {
    /// CGDirectDisplayID of the display the region was on.
    public var displayID: UInt32
    /// Anchor display top-left points.
    public var rect: CGRect
    public init(displayID: UInt32, rect: CGRect) { (self.displayID, self.rect) = (displayID, rect) }

    public struct Participant: Codable, Equatable, Sendable {
        public let id: UInt32
        public let relativeFrame: CGRect
    }
    /// Cocoa frames relative to the anchor. Nil is the original single-display format.
    public var participants: [Participant]?

    public init?(crop: CGRect, layout: DesktopLayout) {
        let touched = layout.participants(in: crop)
        guard let anchor = touched.first, let crop = layout.selection(crop) else { return nil }
        displayID = anchor.id
        let placement = layout.placement(anchor)
        rect = crop.offsetBy(dx: -placement.minX, dy: -placement.minY)
        participants = touched.map { Participant(id: $0.id, relativeFrame: $0.frame.offsetBy(dx: -anchor.frame.minX, dy: -anchor.frame.minY)) }
    }

    public func resolve(layout: DesktopLayout) -> CGRect? {
        guard isValid, let anchor = layout.displays.first(where: { $0.id == displayID }) else { return nil }
        let placement = layout.placement(anchor)
        if let participants {
            for saved in participants {
                guard let current = layout.displays.first(where: { $0.id == saved.id }),
                      current.frame.offsetBy(dx: -anchor.frame.minX, dy: -anchor.frame.minY) == saved.relativeFrame else { return nil }
            }
            let crop = rect.offsetBy(dx: placement.minX, dy: placement.minY)
            return layout.selection(crop)
        }
        return resolve(displays: [(anchor.id, anchor.frame.size)])?.rect.offsetBy(dx: placement.minX, dy: placement.minY)
    }

    var isValid: Bool {
        let limit = CGFloat(Int32.max)
        @inline(__always) func ok(_ v: CGFloat) -> Bool { v.isFinite && abs(v) <= limit }
        let x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height
        guard ok(x), ok(y), ok(w), ok(h), ok(x + w), ok(y + h), w > 0, h > 0 else { return false }
        if let participants {
            guard !participants.isEmpty, participants.count <= 64 else { return false }
            var seen = Set<UInt32>(minimumCapacity: participants.count)
            var hasAnchor = false
            for p in participants {
                guard seen.insert(p.id).inserted else { return false }
                if p.id == displayID { hasAnchor = true }
                let f = p.relativeFrame
                guard ok(f.minX), ok(f.minY), ok(f.maxX), ok(f.maxY), f.width > 0, f.height > 0 else { return false }
            }
            guard hasAnchor else { return false }
        }
        return true
    }

    /// Resolves only on the saved display and clamps the region to its current point bounds.
    /// Returns nil when that display is absent or the region has no usable area.
    public func resolve(displays: [(id: UInt32, size: CGSize)]) -> (id: UInt32, rect: CGRect)? {
        guard isValid else { return nil }
        guard let d = displays.first(where: { $0.id == displayID }) else { return nil }
        guard let r = Geometry.clamp(rect, to: CGRect(origin: .zero, size: d.size)) else { return nil }
        return (d.id, r)
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var options = CaptureOptions()
    public var toolStyles: [ShapeKind: ShapeStyle] = [:]
    public var lastRegion: LastRegion?
    public var saveToFile = true
    /// Folder path; empty means ~/Pictures/ShareX.
    public var saveFolder = ""
    public var playSound = true
    public init() {}

    static let maximumStoredBytes = 1_048_576
    static let maximumUniqueSuffix = 1_000
    public static let maximumJSONDepth = 32

    /// Rejects invalid UTF-8, unescaped control characters, malformed string escapes / unpaired UTF-16 surrogates,
    /// unterminated strings, and excessive nesting before invoking JSONSerialization or JSONDecoder.
    public static func isSafeJSON(_ data: Data, maxDepth: Int = maximumJSONDepth) -> Bool {
        data.withUnsafeBytes { raw in
            let count = raw.count
            var i = 0
            var depth = 0
            var inString = false

            @inline(__always) func hexNibble(_ b: UInt8) -> UInt16? {
                switch b {
                case 0x30...0x39: return UInt16(b - 0x30)
                case 0x41...0x46: return UInt16(b - 0x37)
                case 0x61...0x66: return UInt16(b - 0x57)
                default: return nil
                }
            }

            @inline(__always) func readHex4(at offset: Int) -> UInt16? {
                guard offset + 4 <= count,
                      let h0 = hexNibble(raw[offset]),
                      let h1 = hexNibble(raw[offset + 1]),
                      let h2 = hexNibble(raw[offset + 2]),
                      let h3 = hexNibble(raw[offset + 3]) else { return nil }
                return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
            }

            while i < count {
                let b = raw[i]
                if b < 0x80 {
                    if b < 0x20 {
                        if inString || (b != 0x09 && b != 0x0A && b != 0x0D) { return false }
                        i += 1
                        continue
                    }
                    if inString {
                        if b == 0x5C {
                            guard i + 1 < count else { return false }
                            let esc = raw[i + 1]
                            switch esc {
                            case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                                i += 2
                            case 0x75:
                                guard let unit = readHex4(at: i + 2) else { return false }
                                i += 6
                                if (0xD800...0xDBFF).contains(unit) {
                                    guard i + 6 <= count,
                                          raw[i] == 0x5C, raw[i + 1] == 0x75,
                                          let low = readHex4(at: i + 2),
                                          (0xDC00...0xDFFF).contains(low) else { return false }
                                    i += 6
                                } else if (0xDC00...0xDFFF).contains(unit) {
                                    return false
                                }
                            default:
                                return false
                            }
                        } else {
                            if b == 0x22 { inString = false }
                            i += 1
                        }
                        continue
                    }
                    switch b {
                    case 0x22: inString = true
                    case 0x5B, 0x7B:
                        depth += 1
                        if depth > maxDepth { return false }
                    case 0x5D, 0x7D:
                        if depth > 0 { depth -= 1 }
                    default: break
                    }
                    i += 1
                } else {
                    if b >= 0xC2 && b <= 0xDF {
                        guard i + 1 < count, (raw[i + 1] & 0xC0) == 0x80 else { return false }
                        i += 2
                    } else if b == 0xE0 {
                        guard i + 2 < count, (0xA0...0xBF).contains(raw[i + 1]), (raw[i + 2] & 0xC0) == 0x80 else { return false }
                        i += 3
                    } else if (b >= 0xE1 && b <= 0xEC) || (b >= 0xEE && b <= 0xEF) {
                        guard i + 2 < count, (raw[i + 1] & 0xC0) == 0x80, (raw[i + 2] & 0xC0) == 0x80 else { return false }
                        i += 3
                    } else if b == 0xED {
                        guard i + 2 < count, (0x80...0x9F).contains(raw[i + 1]), (raw[i + 2] & 0xC0) == 0x80 else { return false }
                        i += 3
                    } else if b == 0xF0 {
                        guard i + 3 < count, (0x90...0xBF).contains(raw[i + 1]), (raw[i + 2] & 0xC0) == 0x80, (raw[i + 3] & 0xC0) == 0x80 else { return false }
                        i += 4
                    } else if b >= 0xF1 && b <= 0xF3 {
                        guard i + 3 < count, (raw[i + 1] & 0xC0) == 0x80, (raw[i + 2] & 0xC0) == 0x80, (raw[i + 3] & 0xC0) == 0x80 else { return false }
                        i += 4
                    } else if b == 0xF4 {
                        guard i + 3 < count, (0x80...0x8F).contains(raw[i + 1]), (raw[i + 2] & 0xC0) == 0x80, (raw[i + 3] & 0xC0) == 0x80 else { return false }
                        i += 4
                    } else {
                        return false
                    }
                }
            }
            return !inString
        }
    }

    /// Decodes stored settings. Unknown or corrupt data yields defaults, and missing keys keep
    /// their defaults, so adding a setting never wipes the user's others.
    public static func decode(_ data: Data?) -> AppSettings {
        // Validate depth, control characters, and top-level object structure before JSONDecoder:
        // swift-foundation's JSONDecoder traps on raw control characters in object keys and recurses on nesting.
        guard let data, data.count <= maximumStoredBytes, isSafeJSON(data),
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) is [String: Any],
              let s = try? JSONDecoder().decode(AppSettings.self, from: data) else { return AppSettings() }
        return s
    }

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = AppSettings()
        options = ((try? c.decodeIfPresent(CaptureOptions.self, forKey: .options)) ?? def.options).sanitized()
        toolStyles = ((try? c.decodeIfPresent([ShapeKind: ShapeStyle].self, forKey: .toolStyles)) ?? def.toolStyles)
        toolStyles = Dictionary(uniqueKeysWithValues: toolStyles.map { ($0.key, $0.value.sanitized(for: $0.key)) })
        lastRegion = try? c.decodeIfPresent(LastRegion.self, forKey: .lastRegion)
        if lastRegion?.isValid == false { lastRegion = nil }
        saveToFile = (try? c.decodeIfPresent(Bool.self, forKey: .saveToFile)) ?? def.saveToFile
        saveFolder = (try? c.decodeIfPresent(String.self, forKey: .saveFolder)) ?? def.saveFolder
        playSound = (try? c.decodeIfPresent(Bool.self, forKey: .playSound)) ?? def.playSound
    }

    /// The first of `ShareX_<time>.png`, `ShareX_<time>-2.png`, … that `exists` says is free, so two
    /// captures in the same second never overwrite each other. Falls back to a UUID suffix after a bounded scan.
    public static func uniqueFileName(for date: Date, timeZone: TimeZone = .current, exists: (String) -> Bool) -> String {
        let base = fileName(for: date, timeZone: timeZone)
        if !exists(base) { return base }
        let stem = base.dropLast(4)
        var n = 2
        while n <= maximumUniqueSuffix {
            let candidate = "\(stem)-\(n).png"
            if !exists(candidate) { return candidate }
            n += 1
        }
        return "\(stem)-\(UUID().uuidString).png"
    }

    private static let gregorian = Calendar(identifier: .gregorian)

    /// File name for a saved capture, ShareX-style.
    public static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        let c = gregorian.dateComponents(in: timeZone, from: date)
        let y = c.year ?? 1970, mo = c.month ?? 1, d = c.day ?? 1
        let h = c.hour ?? 0, mi = c.minute ?? 0, s = c.second ?? 0
        @inline(__always) func two(_ v: Int) -> String { v < 10 ? "0\(v)" : "\(v)" }
        let year = y >= 0 && y < 1000 ? String(format: "%04d", y) : "\(y)"
        return "ShareX_\(year)-\(two(mo))-\(two(d))_\(two(h))-\(two(mi))-\(two(s)).png"
    }
}
