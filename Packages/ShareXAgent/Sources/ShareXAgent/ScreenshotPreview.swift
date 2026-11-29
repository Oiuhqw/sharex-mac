import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

enum ScreenshotPreview {
    static let maxPixelSize = 1568
    static let maxFileBytes = 64 * 1024 * 1024
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private struct Session: Decodable {
        struct Artifact: Decodable {
            let id: UUID
            let path: String?
        }
        let artifacts: [Artifact]
    }

    static func imageBlock(for response: AgentResponse) -> JSONValue? {
        guard let session = try? response.result?.decode(Session.self),
              let path = session.artifacts.first(where: { $0.id == response.id })?.path,
              let file = readSafePNG(at: path), file.starts(with: pngSignature),
              let image = scaled(file) else { return nil }
        return .object(["type": .string("image"), "data": .string(image.base64EncodedString()), "mimeType": .string("image/png")])
    }

    private static func readSafePNG(at path: String) -> Data? {
        guard !path.isEmpty, !path.utf8.contains(0) else { return nil }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(),
              info.st_size > 0, info.st_size <= Int64(maxFileBytes) else { return nil }
        let expected = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(min(expected, 1_048_576))
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while data.count <= maxFileBytes {
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if data.count + count > maxFileBytes { return nil }
            data.append(contentsOf: chunk.prefix(count))
        }
        return data.isEmpty ? nil : data
    }

    private static func scaled(_ png: Data) -> Data? {
        #if canImport(ImageIO)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(png as CFData, sourceOptions as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions as CFDictionary) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        guard max(width, height) > maxPixelSize else { return png }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ]
        let output = NSMutableData()
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
        #else
        return png
        #endif
    }
}
