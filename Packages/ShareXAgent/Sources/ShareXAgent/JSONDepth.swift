import Foundation

public enum JSONDepth {
    public static let limit = 32

    /// Foundation also decodes UTF-16 and UTF-32 JSON, and FoundationEssentials' JSONDecoder traps (`try!`) on
    /// unescaped ASCII control characters or invalid UTF-8 byte sequences inside object keys. Reject invalid UTF-8,
    /// unescaped control bytes (< 0x20) inside strings, non-whitespace control bytes outside strings, malformed
    /// string escapes / unpaired UTF-16 surrogates, unterminated strings, and nesting deeper than `limit`.
    public static func isWithinLimit(_ data: Data) -> Bool {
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
                        if b == 0x5C { // '\'
                            guard i + 1 < count else { return false }
                            let esc = raw[i + 1]
                            switch esc {
                            case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: // " \ / b f n r t
                                i += 2
                            case 0x75: // 'u'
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
                        if depth > limit { return false }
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
}
