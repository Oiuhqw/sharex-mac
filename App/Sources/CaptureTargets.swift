import AppKit
@preconcurrency import ScreenCaptureKit
import ShareXAgent

@MainActor
final class CaptureTargets {
    private struct Identity: Equatable, Hashable {
        let kind: TargetKind
        let nativeID: UInt32
        let owner: String
        let width: Double
        let height: Double
        let scale: Double
        let displayFrame: CGRect?

        func hash(into hasher: inout Hasher) {
            hasher.combine(kind)
            hasher.combine(nativeID)
            hasher.combine(owner)
            hasher.combine(width)
            hasher.combine(height)
            hasher.combine(scale)
            if let f = displayFrame {
                hasher.combine(true)
                hasher.combine(f.origin.x)
                hasher.combine(f.origin.y)
                hasher.combine(f.size.width)
                hasher.combine(f.size.height)
            } else {
                hasher.combine(false)
            }
        }
    }
    private struct Entry { let target: CaptureTarget; let identity: Identity }
    private var entries: [String: Entry] = [:]
    private var pendingContent: Task<ContentBox, Error>?
    private let maximumTargets = 2048

    struct Resolved {
        let target: CaptureTarget
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
        let scale: Double
    }

    func list() async throws -> [CaptureTarget] {
        let content = try await content()
        let candidates = current(content)
        var existingByIdentity: [Identity: String] = [:]
        existingByIdentity.reserveCapacity(entries.count)
        for (token, entry) in entries where existingByIdentity[entry.identity] == nil {
            existingByIdentity[entry.identity] = token
        }
        var next: [String: Entry] = [:]
        next.reserveCapacity(min(candidates.count, maximumTargets))
        // `current` gives the displays first, so each window finds its display here.
        var displays: [(token: String, frame: CaptureRegion)] = []
        for candidate in candidates.prefix(maximumTargets) {
            let token = existingByIdentity[candidate.identity] ?? UUID().uuidString
            let frame = CaptureRegion(x: candidate.frame.minX, y: candidate.frame.minY,
                                      width: candidate.identity.width, height: candidate.identity.height)
            var placement: (display: String, region: CaptureRegion)?
            if candidate.identity.kind == .display { displays.append((token, frame)) }
            else { placement = CaptureGeometry.placement(of: frame, on: displays) }
            let value = CaptureTarget(token: token, kind: candidate.identity.kind, name: candidate.name,
                application: candidate.application, widthPoints: candidate.identity.width,
                heightPoints: candidate.identity.height, pixelScale: candidate.identity.scale,
                display: placement?.display, displayRegion: placement?.region)
            next[token] = Entry(target: value, identity: candidate.identity)
        }
        entries = next
        return next.values.map(\.target).sorted {
            if $0.kind != $1.kind { return $0.kind == .display }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func resolve(_ selection: CaptureSelection, recording: Bool = false) async throws -> Resolved {
        guard let entry = entries[selection.target] else {
            throw AgentFailure(.targetNotFound, "The target token expired. List the targets again and select a current target.")
        }
        let content = try await content()
        guard let candidate = current(content, matching: entry.identity).first else {
            throw AgentFailure(.targetNotFound, "The selected target is no longer available.")
        }
        guard candidate.identity == entry.identity else {
            throw AgentFailure(.targetChanged, "The target identity, size, or scale changed. List the targets again and select it.")
        }
        let filter: SCContentFilter
        switch entry.identity.kind {
        case .display:
            guard let display = content.displays.first(where: { $0.displayID == entry.identity.nativeID }) else {
                throw AgentFailure(.targetNotFound, "The selected display disconnected.")
            }
            let ours = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: [])
        case .window:
            guard selection.region == nil else { throw AgentFailure(.invalidRequest, "Regions require a display target.") }
            guard let window = content.windows.first(where: { $0.windowID == entry.identity.nativeID }) else {
                throw AgentFailure(.targetNotFound, "The selected window closed.")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        }
        let config = SCStreamConfiguration()
        config.showsCursor = selection.includeCursor
        config.captureResolution = .best
        config.colorSpaceName = CGColorSpace.sRGB
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        var size = CGSize(width: entry.identity.width, height: entry.identity.height)
        if let region = selection.region {
            try CaptureGeometry.validate(region: region, target: entry.target)
            config.sourceRect = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
            size = config.sourceRect.size
        }
        guard let pixels = Imaging.pixelDimensions(size: size, scale: entry.identity.scale) else {
            throw AgentFailure(.captureFailed, "The target exceeds the image allocation limit.")
        }
        if recording {
            let output = try CaptureGeometry.recordingSize(widthPixels: pixels.width, heightPixels: pixels.height)
            config.width = output.width
            config.height = output.height
            config.queueDepth = 3
            config.pixelFormat = kCVPixelFormatType_32BGRA
        } else { config.width = pixels.width; config.height = pixels.height }
        return Resolved(target: entry.target, filter: filter, configuration: config, scale: entry.identity.scale)
    }

    /// `frame` uses global points with a top-left origin. It is not part of the identity, so a window keeps its
    /// token when it moves.
    private struct Candidate { let identity: Identity; let name: String; let application: String?; let frame: CGRect }

    private func current(_ content: SCShareableContent, matching identity: Identity? = nil) -> [Candidate] {
        let screens = NSScreen.screens
        var values: [Candidate] = content.displays.compactMap { display in
            if let identity, identity.kind != .display || identity.nativeID != display.displayID { return nil }
            guard let screen = screens.first(where: { ScreenCapture.displayID(of: $0) == display.displayID }) else { return nil }
            let uuid = CGDisplayCreateUUIDFromDisplayID(display.displayID)?.takeRetainedValue()
            let owner = uuid.map { CFUUIDCreateString(nil, $0) as String } ?? "display-\(display.displayID)"
            return Candidate(identity: Identity(kind: .display, nativeID: display.displayID, owner: owner,
                width: Double(display.width), height: Double(display.height), scale: Double(screen.backingScaleFactor),
                displayFrame: display.frame), name: screen.localizedName, application: nil, frame: display.frame)
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var runningApps: [pid_t: NSRunningApplication?] = [:]
        values += content.windows.compactMap { window in
            if let identity, identity.kind != .window || identity.nativeID != window.windowID { return nil }
            guard window.isOnScreen, window.windowLayer == 0, window.frame.width > 1, window.frame.height > 1,
                  let app = window.owningApplication, app.processID != selfPID else { return nil }
            let running: NSRunningApplication?
            if let cached = runningApps[app.processID] { running = cached }
            else {
                let lookedUp = NSRunningApplication(processIdentifier: app.processID)
                runningApps[app.processID] = lookedUp
                running = lookedUp
            }
            guard let running else { return nil }
            let owner = "\(app.processID):\(app.bundleIdentifier):\(running.launchDate?.timeIntervalSince1970 ?? 0)"
            let filter = SCContentFilter(desktopIndependentWindow: window)
            return Candidate(identity: Identity(kind: .window, nativeID: window.windowID, owner: owner,
                width: window.frame.width, height: window.frame.height, scale: Double(filter.pointPixelScale), displayFrame: nil),
                name: window.title?.isEmpty == false ? String(window.title!.prefix(512)) : app.applicationName,
                application: app.applicationName, frame: window.frame)
        }
        return values
    }

    private func content() async throws -> SCShareableContent {
        guard CGPreflightScreenCaptureAccess() else { throw AgentFailure(.permissionDenied, "Grant ShareX Screen Recording permission in System Settings, then restart ShareX if required.") }
        if let pendingContent { return try await pendingContent.value.content }
        let task = Task<ContentBox, Error> { @MainActor in
            do {
                return try await AgentCaptureDeadline.run {
                    ContentBox(content: try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true))
                }
            } catch { throw AgentFailure(.captureFailed, "Cannot read capture targets: \(error.localizedDescription)") }
        }
        pendingContent = task
        defer { pendingContent = nil }
        return try await task.value.content
    }

    private struct ContentBox: @unchecked Sendable { let content: SCShareableContent }
}
