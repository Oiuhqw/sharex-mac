// Stand-ins for the Apple frameworks that the storage actor and the capture service use.
// They let the two real files compile and run on Linux. They do not capture a screen.
import Foundation
import ShareXAgent

@MainActor enum Stub {
    static var permission = true
    static var targetMissing = false
    static var captureFails = false
}

typealias CFURL = URL
struct StubImageSource {}
final class CGImage {
    let width = 100
    let height = 50
}
func CGImageSourceCreateWithURL(_ url: CFURL, _ options: Any?) -> StubImageSource? { StubImageSource() }
func CGImageSourceCreateImageAtIndex(_ source: StubImageSource, _ index: Int, _ options: Any?) -> CGImage? { CGImage() }
struct SHA256 {
    mutating func update(data: Data) {}
    func finalize() -> [UInt8] { [0] }
}
extension URLResourceKey {
    static let volumeAvailableCapacityForImportantUsageKey = URLResourceKey.volumeAvailableCapacityKey
}
extension URLResourceValues {
    var volumeAvailableCapacityForImportantUsage: Int64? { volumeAvailableCapacity.map(Int64.init) }
}

@MainActor func CGPreflightScreenCaptureAccess() -> Bool { Stub.permission }
final class SCContentFilter {}
final class SCStreamConfiguration {}

@MainActor final class CaptureTargets {
    struct Resolved {
        let target: CaptureTarget
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
        let scale: Double
    }
    func list() async throws -> [CaptureTarget] { [] }
    func resolve(_ selection: CaptureSelection, recording: Bool = false) async throws -> Resolved {
        guard !Stub.targetMissing else { throw AgentFailure(.targetNotFound, "The selected target is no longer available.") }
        let target = CaptureTarget(token: selection.target, kind: .display, name: "Stub", widthPoints: 100, heightPoints: 50, pixelScale: 1)
        return Resolved(target: target, filter: SCContentFilter(), configuration: SCStreamConfiguration(), scale: 1)
    }
}

struct RecorderStatistics: Sendable {
    let acceptedFrames: Int
    let droppedFrames: Int
    let startedAt: Date?
    let durationSeconds: Double
    let longestSourceGapSeconds: Double
}

struct RecordedVideo: Sendable {
    let width: Int
    let height: Int
    let duration: Double
    let statistics: RecorderStatistics
}

@MainActor final class ScreenRecorder {
    static let supportsClickRings = true
    private let statisticsValue = RecorderStatistics(acceptedFrames: 1, droppedFrames: 0, startedAt: Date(), durationSeconds: 1,
                                                     longestSourceGapSeconds: 0.25)
    init(target: CaptureTargets.Resolved, options: RecordingOptions, url: URL,
         onFailure: @escaping @Sendable (AgentFailure) -> Void,
         onLimit: @escaping @Sendable (String) -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: Data("video".utf8)) else {
            throw AgentFailure(.recordingFailed, "The stub recorder cannot write its file.")
        }
    }
    func start() async throws -> RecorderStatistics { statisticsValue }
    func cancelStartup() {}
    func statistics() async -> RecorderStatistics { statisticsValue }
    func finish() async throws -> RecordedVideo {
        RecordedVideo(width: 100, height: 50, duration: 1, statistics: statisticsValue)
    }
}

@MainActor enum ScreenCapture {
    static func captureAgent(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
        guard !Stub.captureFails else { throw AgentFailure(.captureFailed, "The stub capture failed.") }
        return CGImage()
    }
}

@MainActor enum Export {
    static func encodePNGOffMain(_ image: CGImage, scale: Double) async -> Data? { Data("png".utf8) }
}
